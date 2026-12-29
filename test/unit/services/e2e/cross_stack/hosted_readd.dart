// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/features/e2e/application/add_code_input.dart';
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
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';

/// Provisional bound for B's mailbox to become reachable after `runtimeB.start`
/// (held at most 10 s + 3 s tick + 11 s open; unheld runs ~6-7 s).
/// Each case records its measured time; the bound is never clamped silently.
const qa205ReachableBound = Duration(seconds: 40);

/// Fixed refusal vocabulary from an HTTP status only. A refused upgrade's
/// message carries the mailbox URL, binding and endpoint, so it is never read.
String hostedUpgradeRefusal(int? status) {
  if (status == null) return 'no_status';
  if (const {400, 401, 403, 410, 429, 503}.contains(status)) {
    return 'http_$status';
  }
  if (status >= 400 && status < 500) return 'other_4xx';
  if (status >= 500 && status < 600) return 'other_5xx';
  return 'not_upgraded';
}

/// One poll of B's bounded reachability wait. [refusals] is the hosted
/// worker's per-endpoint counter (HTTP status -> count), never an exception.
/// Only `401` is an expected transition: the connector delivers B's receipt
/// before it registers the new epoch. Returns a failure code or null.
String? qa205ReachabilityFailure(
  Map<String, int> refusals, {
  required bool reachable,
  required bool expired,
}) {
  if (refusals.keys.any((status) => status != '401')) {
    return 'qa205_mailbox_refusal_unexpected';
  }
  if (reachable || !expired) return null;
  return refusals.isEmpty
      ? 'qa205_mailbox_unreachable'
      : 'qa205_mailbox_refusal_persisted';
}

/// The harness-owned failure codes a re-add receipt may carry.
const qa205FailureCodes = {
  'qa205_mailbox_refusal_unexpected',
  'qa205_mailbox_refusal_persisted',
  'qa205_mailbox_unreachable',
  'qa205_member_refused',
  'qa205_hold_expired_unobserved',
  'qa205_hold_frame_unexpected',
};

/// Splits the hosted worker's per-endpoint refusal counters into fixed
/// classes. New B is any endpoint outside {A, connector, old B}; Pair sockets
/// are never counted by the worker. Only endpoint ids are compared here; no
/// id leaves this function.
Map<String, Map<String, int>> qa205RefusalClasses(
  Map<String, dynamic> endpoints, {
  required String endpointA,
  required String connector,
  String? oldB,
}) {
  final classes = <String, Map<String, int>>{
    'newB': {},
    'oldB': {},
    'a': {},
    'connector': {},
  };
  for (final MapEntry(key: id, value: row) in endpoints.entries) {
    final refusals = (row as Map)['refusals'] as Map? ?? const {};
    final bucket = id == endpointA
        ? classes['a']!
        : id == connector
        ? classes['connector']!
        : id == oldB
        ? classes['oldB']!
        : classes['newB']!;
    for (final MapEntry(key: status, value: count) in refusals.entries) {
      bucket[status as String] = (bucket[status] ?? 0) + (count as int);
    }
  }
  return classes;
}

int qa205RefusalTotal(Map<String, int> counts, [String? status]) => counts
    .entries
    .where((entry) => status == null || entry.key == status)
    .fold(0, (total, entry) => total + entry.value);

/// Uses the same controller/provider entry points as the two Devices screens.
/// Only native storage, account identity and the scripted stock engine are
/// fixtures; sockets, relay DOs, connector and background timers stay real.
Future<void> reproduceQa205({
  bool removeLocallyBeforeRevoke = false,
  required String root,
  required String relay,
  required LocalDataIdentity identityA,
  required HermesE2eRuntime runtimeA,
  required DriftHermesMessengerRepository repositoryA,
  required AppDatabase dbA,
  required HermesE2eGatewayStore registryA,
  required String binding,
  required Future<Map<String, dynamic>> Function(String) control,
  required void Function(String) markPhase,
  required Map<String, dynamic> evidence,
  required List<String> appLogs,
  required int? Function(String request) sequenceFor,
}) async {
  final seed = int.parse(
    Platform.environment['CROSS_STACK_READD_SEED'] ?? '205',
  );
  final random = Random(seed);
  // The two re-add cases run in independent hosted worlds in one Flutter
  // process; their protected joining journals must never share a partition.
  final identityB = LocalDataIdentity.authenticated(
    'qa205-device-b-${identityA.namespace}',
  );
  final dbB = AppDatabase.forTesting(
    NativeDatabase(File('$root/app-b.sqlite')),
    localDataIdentity: identityB,
  );
  final repositoryB = DriftHermesMessengerRepository(dbB);
  // The app's own connectivity signal: a mailbox open that reached 101 and
  // was authenticated. Each signal is tagged with the `runtimeB.start` it
  // followed; the reset after a start keeps only that start's own signals.
  var startGeneration = 0;
  var reachedGeneration = -1;
  var reachedB = false;
  final runtimeB = HermesE2eRuntime(
    identity: identityB,
    repository: repositoryB,
    requireCurrent: () {},
    onConnectivity: (id, reachable) {
      if (id == binding && reachable == true) {
        reachedB = true;
        reachedGeneration = startGeneration;
      }
    },
  );
  final holdRegister =
      Platform.environment['CROSS_STACK_READD_HOLD_REGISTER'] == '1';
  evidence['registerHoldMode'] = holdRegister;
  var holdArmed = false;
  var heldReceipt = false;
  // B's revoked endpoint, once known; refusals for it are old B's knocks.
  String? oldEndpointB;
  final runtimeClock = Stopwatch();
  final reachableEvidence = <String, Map<String, int>>{};
  Future<Map<String, dynamic>> relayJson(String path) async {
    final client = HttpClient();
    try {
      final request = await client.getUrl(Uri.parse('$relay$path'));
      request.persistentConnection = false;
      final response = await request.close();
      expect(response.statusCode, 200);
      return protocolMap(jsonDecode(await utf8.decoder.bind(response).join()));
    } finally {
      client.close(force: true);
    }
  }

  // Held-mode probe: did B reach each step while the frame was still held?
  final heldProbe = <String, bool>{};
  Future<bool> registerStillHeld() async =>
      (await relayJson('/__harness/matrix'))['holdRegister'] == true;
  Future<void> probe(String step) async {
    if (!holdArmed) return;
    heldProbe[step] = await registerStillHeld();
    evidence['heldProbe'] = heldProbe;
  }

  Future<Map<String, dynamic>> releaseRegisterHold() async {
    holdArmed = false;
    final hold = protocolMap(
      (await relayJson('/__harness/matrix?holdRegister=0'))['registerHold'],
    );
    evidence['registerHold'] = {
      'heldFrames': hold['heldFrames'],
      'expired': hold['expired'],
      if ((hold['startedAt'] as int) > 0)
        'heldMs': (hold['endedAt'] as int) - (hold['startedAt'] as int),
    };
    return hold;
  }

  /// Ends a held run's hold and judges it. [heldAtRefusal] is whether the
  /// frame was still held when new B's refusal was seen; a hold that ran out
  /// first cannot prove the race. Exactly one frame, of the re-add epoch.
  Future<void> judgeRegisterHold({required bool heldAtRefusal}) async {
    final hold = await releaseRegisterHold();
    final epoch = (await control('/list'))['body']['epoch'];
    final epochs = (hold['epochs'] as List).cast<int>();
    evidence['registerHold'] = {
      ...protocolMap(evidence['registerHold']),
      'heldAtRefusal': heldAtRefusal,
      'epochMatches': epochs.length == 1 && epochs.single == epoch,
    };
    if (hold['heldFrames'] != 1 ||
        epochs.length != 1 ||
        epochs.single != epoch) {
      throw StateError('qa205_hold_frame_unexpected');
    }
    if (!heldAtRefusal) throw StateError('qa205_hold_expired_unobserved');
  }

  final registryB = HermesE2eGatewayStore(
    identity: identityB,
    requireCurrent: () {},
  );
  ProviderContainer container(
    LocalDataIdentity identity,
    HermesE2eRuntime runtime,
    HermesE2eGatewayStore registry,
  ) {
    final result = ProviderContainer(
      overrides: [
        hermesE2eRuntimeProvider.overrideWith((_) async => runtime),
        hermesE2eGatewayStoreProvider.overrideWithValue(registry),
        hermesE2eGatewaysProvider.overrideWith((_) => registry.gateways()),
        hermesRelayBaseUriProvider.overrideWithValue(Uri.parse(relay)),
        e2eBindingRemovalProvider.overrideWith(
          (ref) => E2eBindingRemoval(
            store: registry,
            stopBinding: runtime.stopBinding,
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
    result.read(localDataIdentityProvider.notifier).setForTesting(identity);
    return result;
  }

  final a = container(identityA, runtimeA, registryA);
  final b = container(identityB, runtimeB, registryB);
  final deviceLease = a.listen(
    e2eDevicesControllerProvider(binding),
    (_, _) {},
  );
  final availableLease = a.listen(
    addCodeAvailabilityProvider(binding),
    (_, _) {},
  );
  final devices = a.read(e2eDevicesControllerProvider(binding).notifier);
  final owner = a.read(addCodeControllerProvider(binding).notifier);
  final joiner = b.read(addCodeControllerProvider(null).notifier);
  final readsByOffer = <String, Map<String, int>>{};
  Future<void> recordReads(String operation, {bool joined = true}) async {
    Future<Map<String, dynamic>> snapshot(
      LocalDataIdentity identity,
      String id,
    ) => SecureProtocolStore(
      identity: identity,
      binding: id,
      requireCurrent: () {},
    ).readSnapshot();
    final ownerState = await snapshot(identityA, binding);
    final joinerState = joined
        ? await snapshot(identityB, 'gw-add-code-local')
        : null;
    readsByOffer[operation] = {
      'owner': ownerState['addCodeOwner']['statusReads'] as int,
      'joiner': joinerState?['joining']['statusReads'] as int? ?? 0,
    };
    evidence['statusReadsByOffer'] = readsByOffer;
  }

  Future<void> waitFor(
    Future<bool> Function() condition,
    String code, {
    Duration within = const Duration(seconds: 60),
    Duration poll = const Duration(milliseconds: 100),
  }) async {
    final watch = Stopwatch()..start();
    while (!await condition()) {
      if (watch.elapsed > within) throw StateError(code);
      await Future<void>.delayed(
        poll + Duration(milliseconds: random.nextInt(80)),
      );
    }
  }

  final caseLogStart = appLogs.length;
  final caseStarted = DateTime.now();
  final receiptDiagnostics = <String, List<Map<String, dynamic>>>{};
  void recordReceiptDiagnostics(String operation, int since, DateTime started) {
    final rows = <Map<String, dynamic>>[];
    for (final line in appLogs.skip(since)) {
      if (!line.contains('event=api.add_code.')) continue;
      final stamp = RegExp(r'^\[([^\]]+)\]').firstMatch(line)?.group(1);
      final time = stamp == null
          ? null
          : DateTime.tryParse(stamp.replaceFirst(' ', 'T'));
      final fields = <String, dynamic>{
        if (time != null) 'elapsedMs': time.difference(started).inMilliseconds,
      };
      // Export only the fixed diagnostic vocabulary, never whole log lines.
      for (final match in RegExp(
        r'\b(state|side|waitingFor|pollIntervalMs|count|durationMs|operation)=([a-zA-Z0-9_]+)',
      ).allMatches(line)) {
        fields[match[1]!] = int.tryParse(match[2]!) ?? match[2]!;
      }
      rows.add(fields);
    }
    receiptDiagnostics[operation] = rows;
    evidence['receiptDiagnostics'] = receiptDiagnostics;
  }

  Future<void> enroll(String operation) async {
    void step(String name) => markPhase('${operation}_$name');
    step('offer');
    await owner.start();
    expect(
      owner.view.phase,
      AddCodePhase.showingCode,
      reason: 'qa205_owner_offer_unavailable',
    );
    step('submit');
    final code = removeLocallyBeforeRevoke && operation == 'reenrollment'
        ? decodeAddCodePayload(encodeAddCodePayload(owner.view.code))!
        : owner.view.code;
    expect(code, owner.view.code);
    await joiner.submit(code);
    step('present');
    await joiner.presented();
    step('comparison');
    await waitFor(
      () async {
        await joiner.check();
        // The page paints again when deferred ticket redemption reaches SAS.
        // A readiness receipt requires that display callback, not just a proof.
        if (joiner.view.phase == AddCodePhase.comparing) {
          await joiner.presented();
        }
        await owner.check();
        return joiner.view.phase == AddCodePhase.comparing &&
            owner.view.sas.isNotEmpty;
      },
      'qa205_comparison_unavailable',
      poll: const Duration(seconds: 5),
    );
    expect(owner.view.sas, joiner.view.sas);
    step('joiner_match');
    await joiner.match();
    step('owner_comparison');
    await waitFor(
      () async {
        await owner.check();
        return owner.view.phase == AddCodePhase.comparing;
      },
      'qa205_owner_approval_unavailable',
      poll: const Duration(seconds: 5),
    );
    step('owner_match');
    final receiptLogStart = appLogs.length;
    final approvalStarted = DateTime.now();
    if (holdRegister && operation == 'reenrollment') {
      // Red-test boundary: keep the connector's epoch registration behind
      // B's first upgrade. Armed only here; released from inside chat(B).
      await relayJson('/__harness/matrix?holdRegister=1');
      holdArmed = true;
    }
    await owner.match();
    step('receipt');
    final held = holdArmed;
    heldReceipt = held;
    try {
      if (held) {
        // A real B is its own device and never waits on A. A's check waits on
        // the connector, which is parked behind the held frame, so it runs
        // only after the release (after chat(B)).
        await waitFor(
          () async {
            await joiner.check();
            return joiner.view.phase == AddCodePhase.added;
          },
          'qa205_join_unconfirmed',
          poll: const Duration(milliseconds: 200),
        );
        await probe('added');
      } else {
        await waitFor(
          () async {
            await owner.check();
            await joiner.check();
            return joiner.view.phase == AddCodePhase.added;
          },
          'qa205_join_unconfirmed',
          poll: const Duration(seconds: 5),
        );
      }
    } finally {
      recordReceiptDiagnostics(operation, receiptLogStart, approvalStarted);
    }
    step('runtime');
    runtimeClock
      ..reset()
      ..start();
    startGeneration++;
    await runtimeB.start(await registryB.gateways());
    // Reset the recorder now: drop any signal from before this start (old B
    // on the same binding id), keep the ones this start's own tick raised.
    reachedB = reachedB && reachedGeneration == startGeneration;
  }

  Future<Map<String, Map<String, int>>> refusalClasses() async {
    final endpointA =
        (await BindingKeys(
              SecureProtocolStore(
                identity: identityA,
                binding: binding,
                record: ProtocolRecord.authority,
                requireCurrent: () {},
              ),
            ).publicDevice())['id']
            as String;
    final connector =
        (await control('/list'))['body']['connector']['id'] as String;
    final classes = qa205RefusalClasses(
      protocolMap((await relayJson('/__harness/metrics'))['endpoints']),
      endpointA: endpointA,
      connector: connector,
      oldB: oldEndpointB,
    );
    evidence['refusalClasses'] = classes;
    if (classes['a']!.isNotEmpty || classes['connector']!.isNotEmpty) {
      throw StateError('qa205_member_refused');
    }
    return classes;
  }

  /// Waits like the app: B's own 3 s tick retries the refused open until the
  /// connector has registered the epoch. Refusals come from the hosted
  /// worker's per-endpoint counter, never from an exception; only new-B
  /// refusals feed the wait. In a held run the first new-B refusal releases
  /// the held `register` frame.
  Future<void> awaitReachableB(String operation) async {
    final watch = Stopwatch()..start();
    var newB = <String, int>{};
    void record() {
      reachableEvidence[operation] = {
        'ms': runtimeClock.elapsedMilliseconds,
        'waitMs': watch.elapsedMilliseconds,
        'refusals': qa205RefusalTotal(newB),
      };
      evidence['reachable'] = reachableEvidence;
      evidence['reachableBoundMs'] = qa205ReachableBound.inMilliseconds;
      if (newB.isNotEmpty) {
        final unexpected = newB.keys.where((status) => status != '401');
        evidence['connectRefusal'] = hostedUpgradeRefusal(
          int.tryParse(unexpected.isEmpty ? '401' : unexpected.first),
        );
      }
    }

    while (true) {
      final reached = reachedB;
      newB = (await refusalClasses())['newB']!;
      record();
      if (holdArmed && newB.isNotEmpty) {
        // Read "still held" before releasing: the hold may have run out.
        await judgeRegisterHold(heldAtRefusal: await registerStillHeld());
      } else if (holdArmed && (reached || !await registerStillHeld())) {
        // Reachable, or the hold ran out, with no new-B refusal: no race.
        await judgeRegisterHold(heldAtRefusal: false);
      }
      final failure = qa205ReachabilityFailure(
        newB,
        reachable: reached,
        expired: runtimeClock.elapsed > qa205ReachableBound,
      );
      if (failure != null) throw StateError(failure);
      if (reached) return;
      await Future<void>.delayed(
        Duration(milliseconds: 100 + random.nextInt(80)),
      );
    }
  }

  Future<void> chatOnce(
    DriftHermesMessengerRepository repo,
    String marker, {
    String? reachability,
  }) async {
    await waitFor(
      () async => repo.hasUsableConversationRoot(binding),
      'qa205_chat_scope_unavailable',
      within: const Duration(seconds: 20),
    );
    if (reachability == 'reenrollment') await probe('conversationRoot');
    final runtime = identical(repo, repositoryA) ? runtimeA : runtimeB;
    if (reachability != null) await awaitReachableB(reachability);
    if (reachability == 'reenrollment') await probe('gateway');
    final protocol = (await runtime.gateway(binding)).transport.protocol;
    final endpoint = protocol.endpoint;
    final epoch = (await protocol.store
        .readSnapshot())['list']['body']['epoch'];
    Future<List<dynamic>> storedPublications() async {
      final client = HttpClient();
      try {
        final request = await client.getUrl(
          Uri.parse('$relay/__harness/metrics'),
        );
        request.persistentConnection = false;
        final response = await request.close();
        expect(response.statusCode, 200);
        final body =
            jsonDecode(await utf8.decoder.bind(response).join()) as Map;
        return (body['endpoints'][endpoint]?['storedPublications'] as List?) ??
            [];
      } finally {
        client.close(force: true);
      }
    }

    final observation = <String, dynamic>{
      'waitingFor': 'relay_accepted',
      'relayAccepted': 0,
      'connectorDelivered': 0,
      'appReceived': 0,
    };
    evidence['replyObservation'] = observation;
    final result = await repo.createConversationWithText(binding, marker);
    expect(result.value, isNotNull, reason: result.code);
    final db = identical(repo, repositoryA) ? dbA : dbB;
    final outgoing =
        (await (db.select(db.messages)..where(
                  (row) => row.conversationId.equals(
                    result.value!.localConversationId,
                  ),
                ))
                .get())
            .singleWhere((row) => row.content == marker);
    final messageBinding = await (db.select(
      db.hermesMessageBindings,
    )..where((row) => row.localMessageId.equals(outgoing.id))).getSingle();
    final clientId = messageBinding.clientMessageId!;
    final requestId = await repo.e2eTextRequestId(clientId);
    int delivered() {
      final file = File('$root/effects.json');
      if (!file.existsSync()) return 0;
      final counts =
          (jsonDecode(file.readAsStringSync()) as Map)['counts'] as Map;
      return (counts[clientId] as int?) ?? 0;
    }

    var received = false;
    try {
      await waitFor(() async {
        received = (await db.select(db.messages).get()).any(
          (row) => row.content == 'echo:$marker',
        );
        return received;
      }, 'qa205_reply_missing');
    } finally {
      // Observe the actual request's Stored receipt and engine entry only once
      // the reply observer terminates. No extra polling competes with the gate.
      final sequence = sequenceFor(requestId);
      observation['connectorDelivered'] = delivered();
      observation['appReceived'] = received ? 1 : 0;
      observation['relayAccepted'] =
          sequence != null &&
              (await storedPublications()).any(
                (row) => row['epoch'] == epoch && row['seq'] == sequence,
              )
          ? 1
          : 0;
      observation['waitingFor'] = received
          ? 'complete'
          : (observation['connectorDelivered'] as int) > 0
          ? 'app_received'
          : (observation['relayAccepted'] as int) > 0
          ? 'connector_delivered'
          : 'relay_accepted';
    }
  }

  Future<void> chat(
    DriftHermesMessengerRepository repo,
    String marker, {
    String? reachability,
  }) async {
    final heldChat = holdArmed && reachability == 'reenrollment';
    try {
      await chatOnce(repo, marker, reachability: reachability);
    } finally {
      if (heldChat && holdArmed) {
        // Wait removed (red): chat(B) ended with the frame still armed.
        // Record whether it was still held, then release. The verdict is
        // evidence only; it never replaces chat(B)'s own failure.
        try {
          await judgeRegisterHold(heldAtRefusal: await registerStillHeld());
        } on Object catch (error) {
          evidence['registerHoldVerdict'] = error is StateError
              ? error.message
              : error.runtimeType.toString();
        }
      }
    }
  }

  try {
    markPhase('initial_enrollment');
    await devices.refresh();
    expect(await a.read(addCodeAvailabilityProvider(binding).future), isTrue);
    await enroll('initial');
    await recordReads('initial');
    await devices.refresh();
    expect(devices.devices.length, 2);
    markPhase('initial_chat_b');
    await chat(
      repositoryB,
      'cross-stack-private-before-revoke-b',
      reachability: 'initial',
    );
    markPhase('initial_chat_a');
    await chat(repositoryA, 'cross-stack-private-before-revoke-a');
    final endpointB = devices.devices.singleWhere((row) => !row.current).id;
    oldEndpointB = endpointB;
    if (removeLocallyBeforeRevoke) {
      markPhase('local_removal');
      await b.read(e2eBindingRemovalProvider).removeBinding(binding);
      expect(await registryB.gateways(), isEmpty);
      expect(
        (await control('/list'))['body']['devices'].length,
        2,
        reason: 'local_removal_must_not_mutate_membership',
      );
    }
    markPhase('revoke');
    // Both runtime timers remain active; delay changes their phase relative to
    // the foreground mutation without bypassing real protocol work budgets.
    final jitterMs = random.nextInt(3000);
    await Future<void>.delayed(Duration(milliseconds: jitterMs));
    await devices.revoke(endpointB);
    final list = await control('/list');
    expect(
      list['body']['devices'].length,
      1,
      reason: 'qa205_server_revoke_unconfirmed',
    );
    markPhase('post_revoke_add_availability');
    // A closed old-epoch socket is an expected transition. Require recovery
    // after signed server adoption and Retry, not an instantaneous UI update.
    await waitFor(
      () async {
        await devices.refresh();
        return devices.canAdd;
      },
      'qa205_authority_stuck',
      within: const Duration(seconds: 20),
      poll: const Duration(seconds: 3),
    );
    expect(
      await a.read(addCodeAvailabilityProvider(binding).future),
      isTrue,
      reason: 'qa205_add_disabled_after_server_revoke',
    );
    markPhase('cancel_reoffer');
    await owner.newCode();
    expect(owner.view.phase, AddCodePhase.showingCode);
    final cancelledCode = owner.view.code;
    markPhase('cancel_verify');
    await owner.reject(mismatch: false);
    await recordReads('cancelled', joined: false);
    markPhase('reoffer');
    await owner.newCode();
    expect(owner.view.phase, AddCodePhase.showingCode);
    expect(owner.view.code, isNot(cancelledCode));
    markPhase('reenrollment');
    await joiner.newCode();
    await enroll('reenrollment');
    await recordReads('reenrollment');
    final reenrolled = (await control('/list'))['body']['devices'] as List;
    expect(reenrolled, hasLength(2));
    expect(reenrolled.where((device) => device['id'] == endpointB), isEmpty);
    expect(reenrolled.map((device) => device['id']).toSet(), hasLength(2));
    expect(await registryB.gateways(), hasLength(1));
    markPhase('reenrolled_chat_b');
    await chat(
      repositoryB,
      'cross-stack-private-after-revoke-b',
      reachability: 'reenrollment',
    );
    if (heldReceipt) {
      // A's own receipt check, deferred until the connector was released.
      await owner.check();
    }
    markPhase('reenrolled_chat_a');
    await chat(repositoryA, 'cross-stack-private-after-revoke-a');
    evidence.addAll({
      'localRemovalBeforeRevoke': removeLocallyBeforeRevoke,
      'qrReenrollment': removeLocallyBeforeRevoke,
      'seed': seed,
      'refreshJitterMs': jitterMs,
      'devices': 2,
      'chatReplies': 4,
    });
  } finally {
    recordReceiptDiagnostics('terminal', caseLogStart, caseStarted);
    if (holdArmed) {
      // Never leave the connector's registration held for a later case. A
      // failed release is recorded; it must not replace the primary failure.
      try {
        await releaseRegisterHold();
      } on Object catch (error) {
        evidence['registerHoldReleaseFailed'] = error.runtimeType.toString();
      }
    }
    try {
      // Final per-class counts, and the worker's 401 total for the relay-log
      // cross-check (hosted.py). Counts only; no endpoint id is exported.
      final classes = await refusalClasses();
      evidence['worker401Total'] = classes.values.fold(
        0,
        (total, counts) => total + qa205RefusalTotal(counts, '401'),
      );
    } on Object catch (error) {
      evidence['refusalClassesFailed'] = error is StateError
          ? error.message
          : error.runtimeType.toString();
    }
    availableLease.close();
    deviceLease.close();
    a.dispose();
    b.dispose();
    await runtimeB.close();
    await dbB.close();
  }
}
