// SPDX-License-Identifier: MIT
import '../../../../support/e2e_controller_fixture.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/features/e2e/application/add_code_input.dart';
import 'package:unboundchat/features/e2e/application/devices_controller.dart';
import 'package:unboundchat/features/e2e/data/add_code_availability_provider.dart';
import 'package:unboundchat/features/e2e/data/add_code_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_devices_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/services/e2e/e2e_binding_removal.dart';
import 'package:unboundchat/services/e2e/e2e_binding_removal_provider.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_devices.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';

import 'add_matrix_boundaries.dart';

export 'add_matrix_boundaries.dart' show MatrixFailure;

/// These are real Timer objects created by production AddCodeRefresh. Observing
/// them through the zone does not change their delays or invoke refresh/check.
final class MatrixTimers {
  final clocks = <String, List<Timer>>{};
  T side<T>(String side, T Function() body) => runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
        final timer = parent.createTimer(zone, duration, callback);
        if (StackTrace.current.toString().contains('add_code_refresh.dart')) {
          clocks.putIfAbsent(side, () => []).add(timer);
        }
        return timer;
      },
    ),
  );
  int active(String side) =>
      (clocks[side] ?? []).where((timer) => timer.isActive).length;
}

final class MatrixApp {
  MatrixApp({
    required this.side,
    required this.identity,
    required this.runtime,
    required this.registry,
    required this.repository,
    required this.db,
    required this.relay,
    required this.timers,
    required this.binding,
    this.databasePath,
  }) {
    open();
  }
  final String side, relay, binding;
  final LocalDataIdentity identity;
  final String? databasePath;
  HermesE2eRuntime runtime;
  HermesE2eGatewayStore registry;
  DriftHermesMessengerRepository repository;
  AppDatabase db;
  final MatrixTimers timers;
  late ProviderContainer container;
  late AddCodeController controller;
  final leases = <ProviderSubscription<dynamic>>[];
  void Function()? observeOutcome;

  T act<T>(T Function() callback) => timers.side(side, callback);
  void open() => act(() {
    container = ProviderContainer(
      overrides: [
        hermesE2eRuntimeProvider.overrideWith((_) async => runtime),
        hermesE2eGatewayStoreProvider.overrideWithValue(registry),
        hermesE2eGatewaysProvider.overrideWith((_) => registry.gateways()),
        hermesRelayBaseUriProvider.overrideWithValue(Uri.parse(relay)),
        e2eBindingRemovalProvider.overrideWith(
          (ref) => E2eBindingRemoval(
            store: registry,
            stopBinding: runtime.stopBinding,
            requestMembershipLeave: runtime.requestMembershipLeave,
            clearPushTarget: (_) async {},
            publishRemoval: () async {
              ref.invalidate(hermesE2eGatewaysProvider);
              await ref.read(hermesE2eGatewaysProvider.future);
            },
            requireCurrent: () {},
          ),
        ),
      ],
    );
    container.read(localDataIdentityProvider.notifier).setForTesting(identity);
    if (side == 'owner') {
      leases.add(
        container.listen(e2eDevicesControllerProvider(binding), (_, _) {}),
      );
      leases.add(
        container.listen(addCodeAvailabilityProvider(binding), (_, _) {}),
      );
    }
    controller = container.read(
      addCodeControllerProvider(side == 'owner' ? binding : null).notifier,
    );
    leases.add(
      container.listen(
        addCodeControllerProvider(side == 'owner' ? binding : null),
        (_, _) => observeOutcome?.call(),
      ),
    );
  });

  Future<void> retire() async {
    await controller.actions.close();
    for (final lease in leases) {
      lease.close();
    }
    leases.clear();
    container.dispose();
  }

  /// A fresh provider lifetime reads the same protected records. Positive
  /// consent's monotonic witness is invalidated just as on process restart.
  Future<void> restart({Future<void> Function()? afterClose}) async {
    final saved = await snapshot();
    await retire();
    await runtime.close();
    await runtime.mediaVault?.quiesce();
    await db.close();
    await invalidateMatrixWitness(saved, owner: side == 'owner');
    await afterClose?.call();
    db = AppDatabase.forTesting(
      NativeDatabase(File(databasePath!)),
      localDataIdentity: identity,
    );
    repository = DriftHermesMessengerRepository(db);
    registry = HermesE2eGatewayStore(identity: identity, requireCurrent: () {});
    runtime = HermesE2eRuntime(
      identity: identity,
      repository: repository,
      requireCurrent: () {},
    );
    open();
    await runtime.start(await registry.gateways());
    await act(controller.start);
  }

  Map<String, dynamic> state() => {
    'phase': controller.view.phase.name,
    'outcome': controller.view.outcome.name,
    'terminal': controller.view.isTerminal,
    'busy': controller.busy,
    'remainingMs': controller.view.remaining.inMilliseconds,
    'scheduledRefreshTimers': timers.active(side),
  };

  Future<Map<String, dynamic>> snapshot() async =>
      (await SecureProtocolStore(
        identity: identity,
        binding: side == 'owner' ? binding : 'gw-add-code-local',
        requireCurrent: () {},
      ).readRecord()).snapshot ??
      <String, dynamic>{};
}

Future<void> runAddMatrix({
  required Map<String, dynamic> inputs,
  required LocalDataIdentity identityA,
  required HermesE2eRuntime runtimeA,
  required DriftHermesMessengerRepository repositoryA,
  required AppDatabase dbA,
  required HermesE2eGatewayStore registryA,
  required String binding,
  required Future<Map<String, dynamic>> Function(String) control,
  required Future<Map<String, dynamic>> Function(String) getJson,
  required List<String> logs,
}) async {
  final root = inputs['root'] as String;
  final relay = inputs['relay'] as String;
  final id = (inputs['cases'] as List).single as String;
  final initialMetrics =
      (await getJson('$relay/__harness/metrics'))['endpoints'] as Map;
  int reconnects(Map metrics) => metrics.values.fold<int>(
    0,
    (sum, row) => sum + ((row['connects'] as int) - 1).clamp(0, 100000),
  );
  final initialReconnects = reconnects(initialMetrics);
  final base = id.split('_').first;
  final phase = id.endsWith('_receipt')
      ? 'receipt'
      : id.endsWith('_comparing')
      ? 'comparing'
      : 'showing';
  final timers = MatrixTimers();
  final a = MatrixApp(
    side: 'owner',
    databasePath: '$root/app.sqlite',
    identity: identityA,
    runtime: runtimeA,
    registry: registryA,
    repository: repositoryA,
    db: dbA,
    relay: relay,
    timers: timers,
    binding: binding,
  );
  final identityB = LocalDataIdentity.authenticated('matrix-joiner-$id');
  final dbB = AppDatabase.forTesting(
    NativeDatabase(File('$root/matrix-b.sqlite')),
    localDataIdentity: identityB,
  );
  final repoB = DriftHermesMessengerRepository(dbB);
  final runtimeB = HermesE2eRuntime(
    identity: identityB,
    repository: repoB,
    requireCurrent: () {},
  );
  final registryB = HermesE2eGatewayStore(
    identity: identityB,
    requireCurrent: () {},
  );
  final b = MatrixApp(
    side: 'joiner',
    databasePath: '$root/matrix-b.sqlite',
    identity: identityB,
    runtime: runtimeB,
    registry: registryB,
    repository: repoB,
    db: dbB,
    relay: relay,
    timers: timers,
    binding: binding,
  );
  final watch = Stopwatch()..start();
  final phaseMs = <String, int>{};
  final violations = <Map<String, dynamic>>[];
  final observations = <Map<String, dynamic>>[];
  final reads = <String, Map<String, int>>{};
  final checked = <String>{};
  final evidence = <String, dynamic>{
    'outcomeBoundMs': base == 'M07' ? 10000 : 60000,
    'phaseTimingsKind': 'elapsed_since_case_start',
  };
  var current = 'setup';
  var chatReplies = 0;
  final outcomeClock = MatrixOutcomeClock(() => watch.elapsedMilliseconds);
  void observeTerminal() {
    if (a.controller.view.isTerminal &&
        b.controller.view.isTerminal &&
        outcomeClock.terminalObservedMs == null) {
      outcomeClock.observeTerminal();
      (evidence['terminalObservations'] ??= <Map<String, int>>[]).add({
        'lastActionMs': outcomeClock.lastActionMs,
        'terminalObservedMs': outcomeClock.terminalObservedMs!,
      });
    }
  }

  a.observeOutcome = b.observeOutcome = observeTerminal;

  void mark(String name) {
    current = name;
    var key = name;
    var occurrence = 1;
    while (phaseMs.containsKey(key)) {
      key = '${name}_${++occurrence}';
    }
    phaseMs[key] = watch.elapsedMilliseconds;
    File('$root/hosted-progress.json').writeAsStringSync(
      jsonEncode({
        id: {
          'phase': current,
          'elapsedMs': watch.elapsedMilliseconds,
          'phaseMs': phaseMs,
        },
      }),
    );
  }

  void require(bool value, String invariant, String code) {
    checked.add(invariant);
    if (!value) throw MatrixFailure(invariant, code);
  }

  Future<void> action(MatrixApp app, Future<void> Function() callback) async {
    outcomeClock.action();
    await app.act(callback).timeout(const Duration(seconds: 60));
  }

  void observable(MatrixApp app) {
    final view = app.controller.view;
    if (view.isTerminal || view.phase == AddCodePhase.entering) return;
    require(
      app.controller.busy || timers.active(app.side) > 0,
      'I1',
      '${app.side}_silent_wait',
    );
  }

  Future<void> waitFor(
    bool Function() predicate,
    String code, {
    int seconds = 60,
    bool bothActive = true,
  }) async {
    final end = watch.elapsedMilliseconds + seconds * 1000;
    while (!predicate()) {
      // No test-owned check/poll calls: only the production refresh can move
      // the peers. This is essential to expose a stalled peer.
      if (bothActive) {
        observable(a);
        observable(b);
      }
      if (watch.elapsedMilliseconds >= end) throw MatrixFailure('I1', code);
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    observeTerminal();
    checked.add('I1');
  }

  Future<void> statusReads(String label) async {
    final owner = (await a.snapshot())['addCodeOwner'] as Map?;
    final joiner = (await b.snapshot())['joining'] as Map?;
    final countA = owner?['statusReads'] as int? ?? 0;
    final countB = joiner?['statusReads'] as int? ?? 0;
    reads[label] = {'owner': countA, 'joiner': countB};
    require(countA + countB <= 64, 'I6', 'status_read_cap');
  }

  Future<void> membership(int expected) async {
    final devices = (await control('/list'))['body']['devices'] as List;
    evidence['membershipCount'] = devices.length;
    require(devices.length == expected, 'I3', 'membership_count');
    require(
      devices.map((row) => row['id']).toSet().length == devices.length,
      'I3',
      'duplicate_membership',
    );
    final revoked = evidence['revokedEndpoints'] as List<String>? ?? [];
    require(
      !devices.any((row) => revoked.contains(row['id'])),
      'I3',
      'revoked_endpoint_present',
    );
  }

  Future<void> offer({bool replace = false}) async {
    mark(replace ? 'fresh_offer' : 'offer');
    await action(a, replace ? a.controller.newCode : a.controller.start);
    require(
      a.controller.view.phase == AddCodePhase.showingCode,
      'I1',
      'owner_offer_unavailable',
    );
  }

  Future<void> submit({bool qr = false}) async {
    mark('submit');
    var code = a.controller.view.code;
    if (qr) {
      final payload =
          'ubc-add:1:  ${code.toLowerCase().replaceAll('-', ' - ')}  ';
      final parsed = decodeAddCodePayload(payload);
      require(parsed != null, 'I1', 'scan_payload_rejected');
      code = normalizeAddCodeInput(parsed!);
      evidence['realScanParser'] = true;
    }
    await action(b, () => b.controller.submit(code));
    await action(b, b.controller.presented);
  }

  Future<void> comparison() async {
    mark('comparison');
    await waitFor(
      () => b.controller.view.phase == AddCodePhase.comparing,
      'joiner_comparison_unavailable',
    );
    await action(b, b.controller.presented);
    require(b.controller.view.sas.isNotEmpty, 'I2', 'empty_comparison');
  }

  Future<void> prepare(String stage) async {
    await offer();
    // Showing-code faults precede redemption unless a case explicitly needs
    // a pending ticket to make the peer's cancellation observable.
    if (stage == 'showing') return;
    await submit(qr: base == 'M02');
    await comparison();
    if (stage == 'receipt') {
      mark('joiner_match');
      await action(b, b.controller.match);
      await waitFor(
        () => a.controller.view.phase == AddCodePhase.comparing,
        'owner_comparison_unavailable',
      );
      require(
        a.controller.view.sas == b.controller.view.sas,
        'I2',
        'comparison_mismatch',
      );
      // Hold connector request delivery so owner approval can be in flight
      // while a cancel/restart/socket cut targets the receipt boundary.
      await getJson('$relay/__harness/matrix?holdApproval=1');
      mark('owner_match_in_flight');
      outcomeClock.action();
      unawaited(a.act(a.controller.match));
      await waitFor(
        () => a.controller.view.phase == AddCodePhase.waiting,
        'owner_receipt_boundary_unavailable',
      );
    }
  }

  Future<void> release() async {
    await getJson('$relay/__harness/matrix?holdApproval=0');
  }

  Future<void> activateEnrollment() async {
    mark('post_outcome_activation');
    await (() async {
      await b.runtime.start(await b.registry.gateways());
      await membership(2);
    })().timeout(const Duration(seconds: 60));
  }

  Future<void> finish({bool setup = false}) async {
    await comparison();
    mark('joiner_match');
    await action(b, b.controller.match);
    await waitFor(
      () => a.controller.view.phase == AddCodePhase.comparing,
      'owner_comparison_unavailable',
    );
    require(
      a.controller.view.sas == b.controller.view.sas,
      'I2',
      'comparison_mismatch',
    );
    mark('owner_match');
    await action(a, a.controller.match);
    mark('receipt');
    await waitFor(
      () =>
          b.controller.view.outcome == AddCodeOutcome.confirmed &&
          (setup || a.controller.view.outcome == AddCodeOutcome.confirmed),
      'enrollment_unconfirmed',
    );
    if (!setup) {
      require(outcomeClock.within(60000), 'I1', 'last_action_outcome_bound');
      if ({'M01', 'M02'}.contains(base)) {
        // Observe controller transitions synchronously: runtime reconnect and
        // action completion must not replace the actual terminal timestamp.
        const toleranceMs = 500;
        final terminal = outcomeClock.terminalObservedMs!;
        final submitMs = phaseMs.entries
            .lastWhere(
              (entry) =>
                  entry.key == 'submit' || entry.key.startsWith('submit_'),
            )
            .value;
        final timing = {
          'consentToTerminalMs': terminal - outcomeClock.lastActionMs,
          'submitToTerminalMs': terminal - submitMs,
          'toleranceMs': toleranceMs,
        };
        (evidence['addTimings'] ??= <Map<String, int>>[]).add(timing);
        require(
          timing['consentToTerminalMs']! <= 5000 + toleranceMs,
          'I1',
          'consent_latency_target',
        );
        require(
          timing['submitToTerminalMs']! <= 10000 + toleranceMs,
          'I1',
          'submit_latency_target',
        );
      }
      require(
        a.controller.view.outcome == b.controller.view.outcome,
        'I2',
        'outcome_disagreement',
      );
    } else {
      evidence['setupOwnerOutcome'] = a.controller.view.outcome.name;
    }
    await activateEnrollment();
  }

  Future<void> chat(MatrixApp app) async {
    final marker = 'cross-stack-private-matrix-$id-${app.side}-$chatReplies';
    final end = DateTime.now().add(const Duration(seconds: 60));
    while (!app.repository.hasUsableConversationRoot(binding)) {
      if (DateTime.now().isAfter(end)) {
        throw MatrixFailure('I5', 'chat_scope_missing');
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final result = await app.repository.createConversationWithText(
      binding,
      marker,
    );
    require(result.value != null, 'I5', 'chat_create_failed');
    while (true) {
      final rows = await app.db.select(app.db.messages).get();
      final replies = rows
          .where(
            (row) =>
                row.conversationId == result.value!.localConversationId &&
                row.content == 'echo:$marker',
          )
          .length;
      require(replies <= 1, 'I5', 'duplicate_chat_reply');
      if (replies == 1) break;
      if (DateTime.now().isAfter(end)) {
        throw MatrixFailure('I5', 'chat_reply_missing');
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    chatReplies++;
    checked.add('I5');
  }

  Future<void> chats() async {
    mark('chat_owner');
    await chat(a);
    mark('chat_joiner');
    await chat(b);
  }

  Future<void> revoke({
    bool local = false,
    bool remote = true,
    String? endpointToRemove,
  }) async {
    mark('remove');
    final devices = a.container.read(
      e2eDevicesControllerProvider(binding).notifier,
    );
    await waitFor(
      () => !devices.busy,
      'device_controller_busy',
      bothActive: false,
    );
    await devices.refresh();
    await waitFor(
      () => !devices.busy,
      'device_refresh_busy',
      bothActive: false,
    );
    final rows = devices.devices.where((row) => !row.current).toList();
    if (endpointToRemove != null &&
        !rows.any((row) => row.id == endpointToRemove)) {
      return;
    }
    require(rows.isNotEmpty, 'I3', 'removal_target_missing');
    final endpoint = endpointToRemove ?? rows.first.id;
    if (local) {
      Future<void> leave() =>
          b.container.read(e2eBindingRemovalProvider).removeBinding(binding);
      if (base == 'M04') {
        // The connector must accept with no owner socket and deliver the saved
        // self-removal to the owner's next runtime, without a manual revoke.
        await a.restart(afterClose: leave);
        evidence['leaveOwnerOffline'] = true;
      } else {
        await leave();
      }
      require(
        !(await b.registry.gateways()).containsKey(binding),
        'I3',
        'local_removal_incomplete',
      );
    }
    if (local && !remote) {
      final end = DateTime.now().add(const Duration(seconds: 60));
      while (((await control('/list'))['body']['devices'] as List).any(
        (row) => row['id'] == endpoint,
      )) {
        if (DateTime.now().isAfter(end)) {
          throw MatrixFailure('I1', 'automatic_leave_unconfirmed');
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      (evidence['revokedEndpoints'] ??= <String>[]).add(endpoint);
      await membership(1);
      final ownerDevices = a.container.read(
        e2eDevicesControllerProvider(binding).notifier,
      );
      final confirmedBy = DateTime.now().add(const Duration(seconds: 20));
      do {
        await ownerDevices.refresh();
        if (ownerDevices.canAdd) break;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      } while (DateTime.now().isBefore(confirmedBy));
      require(ownerDevices.canAdd, 'I4', 'owner_add_authority_stuck');
    }
    if (remote) {
      final before =
          ((await control('/list'))['body']['devices'] as List).length;
      final end = DateTime.now().add(const Duration(seconds: 60));
      await devices.revoke(endpoint).timeout(const Duration(seconds: 60));
      (evidence['removalControllerStates'] ??= <Map<String, dynamic>>[]).add({
        'busy': devices.busy,
        'result': devices.result?.name,
        'authority': devices.addAuthority.name,
        'rows': devices.devices.length,
      });
      while (((await control('/list'))['body']['devices'] as List).any(
        (row) => row['id'] == endpoint,
      )) {
        if (DateTime.now().isAfter(end)) {
          throw MatrixFailure('I1', 'revocation_unconfirmed');
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      (evidence['revokedEndpoints'] ??= <String>[]).add(endpoint);
      await membership(before - (before > 1 ? 1 : 0));
      final authorityEnd = DateTime.now().add(const Duration(seconds: 20));
      do {
        await waitFor(
          () => !devices.busy,
          'authority_refresh_busy',
          bothActive: false,
        );
        await devices.refresh();
        if (devices.canAdd) break;
        await Future<void>.delayed(const Duration(seconds: 1));
      } while (DateTime.now().isBefore(authorityEnd));
      require(devices.canAdd, 'I4', 'owner_add_authority_stuck');
    }
  }

  Future<void> refusal({int seconds = 60}) async {
    mark('refusal');
    await waitFor(
      () => a.controller.view.isTerminal && b.controller.view.isTerminal,
      'peer_refusal_unconfirmed',
      seconds: seconds,
    );
    require(
      a.controller.view.outcome == AddCodeOutcome.refused &&
          b.controller.view.outcome == AddCodeOutcome.refused,
      'I2',
      'refusal_disagreement',
    );
    require(
      outcomeClock.within(seconds * 1000),
      'I1',
      'refusal_response_bound',
    );
    await membership(1);
  }

  Future<void> fresh() async {
    mark('next_attempt');
    await action(b, b.controller.newCode);
    await offer(replace: true);
    await submit();
    await finish();
    await chats();
    checked.add('I4');
  }

  Future<void> capture(String label) async {
    observations.add({
      'at': label,
      'elapsedMs': watch.elapsedMilliseconds,
      'owner': a.state(),
      'joiner': b.state(),
    });
    await statusReads(label);
  }

  void record(Object error, StackTrace stack) {
    violations.add({
      'invariant': error is MatrixFailure ? error.invariant : 'harness',
      'code': error is MatrixFailure
          ? error.code
          : error is TimeoutException
          ? 'action_timeout_unknown'
          : 'matrix_assertion_failed',
      'phase': current,
      'owner': a.state(),
      'joiner': b.state(),
      'locations': RegExp(r'([a-zA-Z0-9_]+\.dart):([0-9]+)')
          .allMatches(stack.toString())
          .take(6)
          .map((match) => '${match[1]}:${match[2]}')
          .toList(),
    });
  }

  try {
    await b.act(b.controller.start);
    await a.container
        .read(e2eDevicesControllerProvider(binding).notifier)
        .refresh();
    require(
      await a.container.read(addCodeAvailabilityProvider(binding).future),
      'I1',
      'add_unavailable',
    );
    switch (base) {
      case 'M01' || 'M02' || 'M03' || 'M04' || 'M05' || 'M05b':
        await offer();
        await submit(qr: base == 'M02');
        await finish(setup: !{'M01', 'M02'}.contains(base));
        await chats();
        await capture('initial_added');
        if (base == 'M05b') {
          // Enroll another member so the concurrent revoke is a distinct
          // membership change. Two foreground owners start at the same epoch.
          final initialJoinerEndpoint =
              (await BindingKeys(
                    SecureProtocolStore(
                      identity: identityB,
                      binding: binding,
                      record: ProtocolRecord.authority,
                      requireCurrent: () {},
                    ),
                  ).publicDevice())['id']
                  as String;
          final identityC = LocalDataIdentity.authenticated('matrix-race-$id');
          final dbC = AppDatabase.forTesting(
            NativeDatabase(File('$root/matrix-c.sqlite')),
            localDataIdentity: identityC,
          );
          final repoC = DriftHermesMessengerRepository(dbC);
          final runtimeC = HermesE2eRuntime(
            identity: identityC,
            repository: repoC,
            requireCurrent: () {},
          );
          final c = MatrixApp(
            side: 'third',
            identity: identityC,
            runtime: runtimeC,
            registry: HermesE2eGatewayStore(
              identity: identityC,
              requireCurrent: () {},
            ),
            repository: repoC,
            db: dbC,
            relay: relay,
            timers: timers,
            binding: binding,
          );
          await offer(replace: true);
          await action(c, () => c.controller.submit(a.controller.view.code));
          await waitFor(
            () => c.controller.view.phase == AddCodePhase.comparing,
            'race_member_comparison_unknown',
          );
          await action(c, c.controller.presented);
          await action(c, c.controller.match);
          await waitFor(
            () => a.controller.view.phase == AddCodePhase.comparing,
            'race_owner_comparison_unknown',
          );
          await action(a, a.controller.match);
          await waitFor(
            () =>
                c.controller.view.outcome == AddCodeOutcome.confirmed &&
                a.controller.view.outcome == AddCodeOutcome.confirmed,
            'race_member_enrollment_unknown',
          );
          await membership(3);
          final cState = (await c.snapshot())['joining'] as Map?;
          evidence['raceMemberReads'] = cState?['statusReads'] ?? 0;
          require(
            (evidence['raceMemberReads'] as int) <= 32,
            'I6',
            'race_member_status_cap',
          );
          // A second real membership service bypasses only the foreground
          // singleton's busy-button fence, modeling independent owner work.
          final competitorFixture =
              E2eControllerFixture<E2eDevicesController, E2eDevicesState>(
                () => E2eDevicesController(
                  (ref) => HermesE2eDevices(
                    store: SecureProtocolStore(
                      identity: identityA,
                      binding: binding,
                      requireCurrent: () {},
                    ),
                    keys: BindingKeys(
                      SecureProtocolStore(
                        identity: identityA,
                        binding: binding,
                        record: ProtocolRecord.authority,
                        requireCurrent: () {},
                      ),
                    ),
                    gateway: () => a.runtime.gateway(binding),
                    commitAndReconnect: (body) =>
                        a.runtime.commitMembership(binding, body),
                  ),
                ),
              );
          final competitor = competitorFixture.notifier;
          try {
            await b.container
                .read(e2eBindingRemovalProvider)
                .removeBinding(binding);
            final d1 = a.container.read(
              e2eDevicesControllerProvider(binding).notifier,
            );
            final d2 = competitor;
            await d1.refresh();
            final endpoints = [
              initialJoinerEndpoint,
              d1.devices
                  .singleWhere(
                    (row) => !row.current && row.id != initialJoinerEndpoint,
                  )
                  .id,
            ];
            await waitFor(
              () => !d1.busy && !d2.busy,
              'race_controller_busy',
              bothActive: false,
            );
            final raceLogStart = logs.length;
            await Future.wait([
              d1.revoke(endpoints[0]),
              d2.revoke(endpoints[1]),
            ]);
            require(
              logs
                  .skip(raceLogStart)
                  .any((line) => line.contains('revision_conflict')),
              'coverage',
              'revision_conflict_not_observed',
            );
            evidence['raceControllerResults'] = {
              'primary': d1.result?.name,
              'competing': d2.result?.name,
            };
            for (final endpoint in endpoints) {
              await revoke(endpointToRemove: endpoint);
            }
            await membership(1);
          } finally {
            await c.retire();
            await runtimeC.close();
            await dbC.close();
            competitorFixture.container.dispose();
          }
        } else {
          await revoke(
            local: {'M04', 'M05'}.contains(base),
            remote: base != 'M04',
          );
        }
        if ({'M03', 'M04', 'M05', 'M05b'}.contains(base)) {
          await fresh();
          await capture('readded');
        }
      case 'M06' || 'M07' || 'M11' || 'M12' || 'M13' || 'M14':
        await prepare(phase);
        if (phase == 'showing' && {'M07', 'M12'}.contains(base)) {
          await submit();
          requireMatrixPendingTicket(await b.snapshot());
          require(
            a.controller.view.phase == AddCodePhase.showingCode,
            'setup',
            'showing_boundary_already_passed',
          );
        }
        if (phase == 'showing') {
          evidence['boundary'] = {'M07', 'M12'}.contains(base)
              ? 'ticket_pending_before_verified_offer'
              : 'before_redemption';
        }
        final oldCode = a.controller.view.code;
        await capture('before_fault');
        mark('fault_$phase');
        if (base == 'M06' || base == 'M07') {
          final target = base == 'M06' ? a : b;
          final cancellation = action(
            target,
            () => target.controller.reject(mismatch: false),
          );
          await release();
          await cancellation;
          if (phase == 'showing') {
            if (base == 'M06') {
              await action(b, () => b.controller.submit(oldCode));
            }
          }
          if (phase == 'receipt') {
            await waitFor(
              () =>
                  a.controller.view.isTerminal && b.controller.view.isTerminal,
              'cancel_receipt_unknown',
              seconds: base == 'M07' ? 10 : 60,
            );
            require(
              a.controller.view.outcome == b.controller.view.outcome,
              'I2',
              'cancel_outcome_disagreement',
            );
            if (b.controller.view.outcome != AddCodeOutcome.confirmed) {
              await membership(1);
            }
          } else {
            await refusal(seconds: base == 'M07' ? 10 : 60);
          }
          if (base == 'M07') {
            require(
              outcomeClock.within(10000),
              'I1',
              'joiner_cancel_response_bound',
            );
          }
        } else if (base == 'M11' || base == 'M12') {
          // Process death loses monotonic consent even in a reused test VM.
          final target = base == 'M11' ? a : b;
          evidence['restartScope'] = 'database_runtime_providers';
          evidence['deadlineInvalidationScope'] = 'restarted_peer_only';
          await target
              .restart(afterClose: release)
              .timeout(const Duration(seconds: 60));
          await release();
          // Recovery must refuse when consent's elapsed-time witness is gone.
          await waitFor(
            () => target.controller.view.isTerminal,
            'restart_outcome_unknown',
          );
          if (phase == 'receipt' &&
              target.controller.view.outcome == AddCodeOutcome.confirmed) {
            await waitFor(
              () =>
                  a.controller.view.outcome == AddCodeOutcome.confirmed &&
                  b.controller.view.outcome == AddCodeOutcome.confirmed,
              'restart_peer_receipt_unknown',
            );
          } else {
            if (base == 'M11' && phase == 'showing') {
              await action(b, () => b.controller.submit(oldCode));
            }
            await refusal();
          }
        } else if (base == 'M13') {
          File('$root/matrix-restart-connector').writeAsStringSync('restart');
          await waitFor(
            () => File('$root/matrix-restarted-connector').existsSync(),
            'connector_restart_unknown',
            bothActive: false,
          );
          await release();
          if (phase == 'showing') await submit();
          if (phase != 'receipt') {
            await finish();
          } else {
            await waitFor(
              () =>
                  a.controller.view.isTerminal && b.controller.view.isTerminal,
              'restart_receipt_unknown',
            );
            require(
              a.controller.view.outcome == b.controller.view.outcome,
              'I2',
              'restart_outcome_disagreement',
            );
          }
        } else {
          final side = id.contains('_owner_') ? a : b;
          String endpoint;
          if (side == a) {
            endpoint =
                (await control('/list'))['body']['devices'][0]['id'] as String;
          } else {
            final state = await b.snapshot();
            final joining = state['joining'] as Map?;
            // Before redeem, the joiner has no socket. Cutting its first real
            // bootstrap socket instead exercises loss at this boundary.
            if (joining == null) await submit();
            final local = (await b.snapshot())['joining'] as Map;
            final storeBinding = local['storageBinding'] ?? local['binding'];
            evidence['joinerStorageLocated'] = storeBinding != null;
            var metrics =
                (await getJson('$relay/__harness/metrics'))['endpoints'] as Map;
            final ownerId = (await control(
              '/list',
            ))['body']['devices'][0]['id'];
            final connectorId = (await control(
              '/list',
            ))['body']['connector']['id'];
            final socketDeadline = DateTime.now().add(
              const Duration(seconds: 60),
            );
            while (!metrics.keys.any(
              (key) => key != ownerId && key != connectorId,
            )) {
              if (DateTime.now().isAfter(socketDeadline)) {
                throw MatrixFailure(
                  'coverage',
                  'joiner_socket_not_established',
                );
              }
              await Future<void>.delayed(const Duration(milliseconds: 100));
              metrics =
                  (await getJson('$relay/__harness/metrics'))['endpoints']
                      as Map;
            }
            endpoint = metrics.keys.cast<String>().firstWhere(
              (key) => key != ownerId && key != connectorId,
            );
          }
          final beforeCut =
              (await getJson(
                    '$relay/__harness/metrics',
                  ))['endpoints'][endpoint]['cuts']
                  as int;
          await getJson('$relay/__harness/cut?endpoint=$endpoint&immediate=1');
          await release();
          if (side == a && phase == 'showing') await submit();
          final cutDeadline = DateTime.now().add(const Duration(seconds: 60));
          while ((await getJson(
                '$relay/__harness/metrics',
              ))['endpoints'][endpoint]['cuts'] ==
              beforeCut) {
            observable(a);
            observable(b);
            if (DateTime.now().isAfter(cutDeadline)) {
              throw MatrixFailure('coverage', 'socket_cut_not_observed');
            }
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
          evidence['socketCutObserved'] = true;
          if (phase != 'receipt') {
            await finish();
          } else {
            await waitFor(
              () =>
                  a.controller.view.isTerminal && b.controller.view.isTerminal,
              'socket_receipt_unknown',
            );
          }
          require(
            a.controller.view.outcome == b.controller.view.outcome,
            'I2',
            'socket_outcome_disagreement',
          );
        }
        require(
          a.controller.view.isTerminal && b.controller.view.isTerminal,
          'I1',
          'fault_outcome_unknown',
        );
        observeTerminal();
        require(
          outcomeClock.within(base == 'M07' ? 10000 : 60000),
          'I1',
          'fault_last_action_outcome_bound',
        );
        require(
          a.controller.view.outcome == b.controller.view.outcome,
          'I2',
          'fault_outcome_disagreement',
        );
        if (b.controller.view.outcome == AddCodeOutcome.confirmed) {
          await activateEnrollment();
          await chats();
          await revoke();
        }
      case 'M08':
        await offer();
        for (var attempt = 0; attempt < 3; attempt++) {
          await action(b, () => b.controller.submit('ABCD-EFGH-JKLM-NPQR'));
          require(
            b.controller.view.outcome != AddCodeOutcome.confirmed,
            'I2',
            'wrong_code_accepted',
          );
          await action(b, b.controller.newCode);
        }
        await submit();
        await finish();
        await chats();
        await revoke();
      case 'M09':
        await offer();
        final expiredCode = a.controller.view.code;
        final remaining = a.controller.view.remaining;
        evidence['realExpiryWaitMs'] = remaining.inMilliseconds;
        mark('real_offer_expiry');
        await Future<void>.delayed(remaining + const Duration(seconds: 1));
        await action(b, () => b.controller.submit(expiredCode));
        await refusal();
      case 'M10':
        await offer();
        final reused = a.controller.view.code;
        await submit();
        await finish();
        await chats();
        // A separate protected identity, never the first joiner's resume path.
        final cIdentity = LocalDataIdentity.authenticated('matrix-second-$id');
        final cRegistry = HermesE2eGatewayStore(
          identity: cIdentity,
          requireCurrent: () {},
        );
        final c = MatrixApp(
          side: 'second',
          identity: cIdentity,
          runtime: runtimeB,
          registry: cRegistry,
          repository: repoB,
          db: dbB,
          relay: relay,
          timers: timers,
          binding: binding,
        );
        try {
          await action(c, () => c.controller.submit(reused));
          await waitFor(
            () => c.controller.view.isTerminal,
            'second_redeemer_unknown',
            bothActive: false,
          );
          require(
            c.controller.view.outcome == AddCodeOutcome.refused,
            'I2',
            'code_reused',
          );
          await membership(2);
        } finally {
          await c.retire();
        }
        await revoke();
      case 'M15':
        await offer();
        var previous = a.controller.view.code;
        await action(a, () => a.controller.reject(mismatch: false));
        await action(a, a.controller.resumeOrReplace);
        require(
          a.controller.view.phase == AddCodePhase.showingCode &&
              a.controller.view.code != previous,
          'I4',
          'stale_after_cancel',
        );
        await submit();
        await finish();
        await chats();
        await revoke();
        await action(a, a.controller.resumeOrReplace);
        require(
          a.controller.view.phase == AddCodePhase.showingCode,
          'I4',
          'stale_after_success',
        );
        previous = a.controller.view.code;
        await action(b, b.controller.newCode);
        await submit();
        await comparison();
        await action(a, () => a.controller.reject(mismatch: true));
        await refusal();
        await action(a, a.controller.resumeOrReplace);
        require(
          a.controller.view.phase == AddCodePhase.showingCode &&
              a.controller.view.code != previous,
          'I4',
          'stale_after_failure',
        );
        await action(a, () => a.controller.reject(mismatch: false));
      case 'M16':
        await offer();
        await submit();
        await comparison();
        await action(b, b.controller.match);
        await waitFor(
          () => a.controller.view.phase == AddCodePhase.comparing,
          'owner_comparison_unavailable',
        );
        await action(a, () => a.controller.reject(mismatch: true));
        await refusal();
      case 'M17':
        await getJson('$relay/__harness/matrix?latencyMs=2000');
        await offer();
        await submit();
        await finish();
        await chats();
        await getJson('$relay/__harness/matrix?latencyMs=0');
        await revoke();
      default:
        throw MatrixFailure('coverage', 'unknown_matrix_case');
    }
    await capture('scenario_outcome');
  } on Object catch (error, stack) {
    record(error, stack);
  }
  // Continue to I4 even after a failure. Its result cannot erase the original.
  try {
    await release();
    await getJson('$relay/__harness/matrix?latencyMs=0');
    await capture('before_recovery');
    if (!a.controller.view.isTerminal) {
      await action(a, () => a.controller.reject(mismatch: false));
    }
    if (!b.controller.view.isTerminal &&
        b.controller.view.phase != AddCodePhase.entering) {
      await action(b, () => b.controller.reject(mismatch: false));
    }
    while (((await control('/list'))['body']['devices'] as List).length > 1) {
      await revoke();
    }
    await fresh();
    await capture('fresh_added');
  } on Object catch (error, stack) {
    record(error, stack);
  }
  try {
    await statusReads('final');
    require(
      !logs.any((line) => line.contains('cross-stack-private-matrix-')),
      'I7',
      'content_in_app_logs',
    );
  } on Object catch (error, stack) {
    record(error, stack);
  }
  evidence['refreshEvidence'] = logs
      .where(
        (line) =>
            line.contains('side=') &&
            (line.contains('operation=reconcile') ||
                line.contains('state=queued_read_scheduled')),
      )
      .toList()
      .reversed
      .take(24)
      .map(
        (line) => {
          for (final match in RegExp(
            r'(state|side|waitingFor|enabled|count|remainingMs|pollIntervalMs|reason|errorCode)=([a-zA-Z0-9_]+)',
          ).allMatches(line))
            match[1]!: match[2]!,
        },
      )
      .toList()
      .reversed
      .toList();
  // Keep content-free membership transitions in the receipt: private harness
  // logs are erased during cleanup, and flat error codes lose causal ordering.
  evidence['membershipEvidence'] = logs
      .where(
        (line) =>
            line.contains('stage=membership_') ||
            line.contains('state=membership_') ||
            line.contains('state=revoke_'),
      )
      .toList()
      .reversed
      .take(128)
      .map(
        (line) => {
          for (final match in RegExp(
            r'(event|stage|state|reason|errorCode|count|expectedCount|durationMs|elapsedMs)=([a-zA-Z0-9_.]+)',
          ).allMatches(line))
            match[1]!: match[2]!,
        },
      )
      .toList()
      .reversed
      .toList();
  evidence['productionCodes'] = logs
      .expand(
        (line) => RegExp(
          r'(?:errorCode|reason|relayError)=([a-z][a-z0-9_]{0,63})(?:\s|$)',
        ).allMatches(line).map((match) => match[1]!),
      )
      .toSet()
      .toList();
  evidence['connectorCodes'] =
      ((await control('/diagnostics'))['codes'] as List).toSet().toList();
  final relayMetrics =
      (await getJson('$relay/__harness/metrics'))['endpoints'] as Map;
  evidence['relayCodes'] = relayMetrics.values
      .expand((row) => (row['errors'] as Map).keys.cast<String>())
      .toSet()
      .toList();
  evidence.addAll({
    'violations': violations,
    'checkedInvariants': checked.toList()..sort(),
    'statusReadsByAttempt': reads,
    'observations': observations,
    'chatReplies': chatReplies,
    'owner': a.state(),
    'joiner': b.state(),
  });
  await a.retire();
  await b.retire();
  await b.runtime.close();
  await b.db.close();
  if (!identical(a.runtime, runtimeA)) await a.runtime.close();
  if (!identical(a.db, dbA)) await a.db.close();
  final receipt = {
    'id': id,
    'status': violations.isEmpty ? 'passed' : 'failed',
    'phase': current,
    'durationMs': watch.elapsedMilliseconds,
    'phaseMs': phaseMs,
    'operationCount': ((await control('/state'))['inbox'] as List).length,
    'effectCount': chatReplies,
    'reconnectCount': reconnects(relayMetrics) - initialReconnects,
    ...evidence,
  };
  File(
    '$root/hosted-cases.json',
  ).writeAsStringSync(jsonEncode([receipt]), flush: true);
  expect(violations, isEmpty, reason: 'add_matrix_case_red');
}
