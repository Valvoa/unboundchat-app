// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../features/e2e/application/add_code_controller.dart';
import '../hermes/hermes_e2e_mailbox.dart';
import 'add_code_budget.dart';
import 'add_code_deadline.dart';
import 'add_code_diagnostics.dart';
import 'add_code_refresh.dart';
import 'add_code_wire.dart';
import 'device_profiles.dart';
import 'protocol/protocol.dart';
import 'protocol/trusted_add_auto.dart';
import 'protocol/trusted_add_code.dart';
import 'protocol/trusted_add_auto_discovery.dart';
import 'trusted_add_auto_diagnostics.dart';
import 'trusted_add_auto_relay.dart';
import 'trusted_add_auto_session.dart';
import 'trusted_add_auto_wire.dart';
import 'trusted_add_auto_evidence_reader.dart';

part 'trusted_add_auto_joiner_pair.dart';

/// A selected r7 join never returns to discovery. Provisional keys and exact
/// packets remain outside the installed-agent registry until verified commit.
final class TrustedAddAutoJoiner
    implements AddCodeActions, AddCodeForegroundActions {
  TrustedAddAutoJoiner({
    required this.local,
    required this.storeFor,
    required this.keysFor,
    required this.relay,
    required this.connect,
    required this.install,
    required this.removeRevokedBinding,
    this.readProfile = readLocalDeviceProfile,
    int Function()? now,
    this.automatic = true,
  }) : now = now ?? (() => DateTime.now().millisecondsSinceEpoch);
  final SecureProtocolStore local;
  final SecureProtocolStore Function(String) storeFor;
  final BindingKeys Function(String) keysFor;
  final TrustedAddAutoRelay relay;
  final Future<HermesMailboxSession> Function(Map<String, dynamic>, BindingKeys)
  connect;
  final Future<void> Function(SecureProtocolStore, BindingKeys, String) install;
  final Future<void> Function(String) removeRevokedBinding;
  final Future<LocalDeviceProfile> Function() readProfile;
  final int Function() now;
  final bool automatic;
  bool _terminalCleanupPending = false;
  @override
  void Function() onChanged = () {};
  @override
  AddCodeView view = const AddCodeView(AddCodePhase.entering);
  SecureProtocolStore? _store, _target;
  BindingKeys? _keys;
  TrustedAddAutoSession? _session;
  HermesMailboxSession? _socket;
  Future<void>? _reader, _working, _history;
  AddCodeRefresh? _refresh;
  bool _closed = false, _rejected = false;
  bool _foreground = false;
  bool _checkQueued = false;
  late final _flow = AddAutoFlow(AddAutoSide.joiner);
  StreamSubscription<AddCodeDeadline>? _witnessLoss;
  final _sentOnSocket = <String>{};
  Future<Map<String, dynamic>?> _joining() async =>
      (await local.readRecord()).snapshot?['r7Joining']
          as Map<String, dynamic>?;
  Future<Map<String, dynamic>> _op() async =>
      protocolMap((await _store!.readSnapshot())['addAuto']);
  void _show(
    AddCodePhase phase, {
    bool durable = false,
    bool? terminal,
    AddCodeOutcome? outcome,
    AddCodeEndReason? endReason,
  }) {
    if (_closed) return;
    view = AddCodeView(
      phase,
      automatic: true,
      localRejectionDurable: durable,
      terminal: terminal,
      outcome: outcome,
      endReason: endReason,
    );
    if (view.isTerminal) _flow.phase(AddAutoPhase.uiTerminal);
    onChanged();
  }

  void _attach(Map<String, dynamic> joining) {
    final id = joining['keyBinding'] as String;
    _store = storeFor(id);
    _keys = keysFor(id);
    _session = TrustedAddAutoSession(
      store: _store!,
      sign: _keys!.sign,
      owner: false,
      now: now,
      deadlineNamespace: 'r7_join_$id',
      readPins: (binding) async =>
          (await storeFor(binding).readRecord()).snapshot,
    );
  }

  Future<void> _run(Future<void> Function() action) {
    if (_closed) return Future.value();
    if (_working != null) return _working!;
    final work = () async {
      final trace = AddAutoTrace(AddAutoOperation.install, AddAutoSide.joiner);
      try {
        await action();
        trace.finish();
      } on AddAutoDiscoveryFallback {
        // Relay owns classification; dispatch owns fallback admission.
        trace.degrade(AddAutoFailure.unavailable);
        rethrow;
        // log-hygiene: ignore AddAutoTrace.failed emits the registered operation outcome, typed error and stable content-free code.
      } on Object catch (error) {
        trace.failed(error);
        // Sends can fail before _next owns a read. Retire that socket too;
        // the saved request and pre-replay observation remain unchanged.
        final socket = _socket;
        _socket = null;
        await socket?.close();
        final saved = await _joining();
        var observe = false;
        if (_session != null &&
            (await _store!.readRecord()).snapshot?['addAuto']?['request'] !=
                null) {
          await _store!.transaction(
            (s) async => s['addAuto']['observeBeforeReplay'] = true,
          );
          observe = true;
        }
        _show(
          _rejected
              ? AddCodePhase.rejected
              : saved == null
              ? AddCodePhase.unavailable
              : AddCodePhase.unknown,
          durable: saved?['rejection'] != null,
          terminal: saved == null ? true : null,
        );
        final verified = (await _store?.readRecord())?.snapshot?['addAuto'];
        if (verified?['groupTerminal'] != null) {
          _projectGroupTerminal(protocolMap(verified));
        }
        if (observe) {
          _arm();
          _refresh?.retryQueued();
        }
      } finally {
        if (await _joining() != null) _arm();
      }
    }();
    _working = work.whenComplete(() {
      _working = null;
      if (_checkQueued) {
        _checkQueued = false;
        _refresh?.notice();
      }
    });
    return _working!;
  }

  void _arm() {
    if (automatic &&
        !_closed &&
        (!view.isTerminal || _rejected || _terminalCleanupPending)) {
      _refresh ??=
          AddCodeRefresh(
              refresh: check,
              side: 'joiner',
              queuedReadDelays: trustedAddAutoPendingReadDelays,
            )
            ..setForeground(_foreground)
            ..start();
      _witnessLoss ??= AddCodeDeadline.losses.listen((_) => _refresh?.notice());
    }
  }

  @override
  Future<void> start() => _run(() async {
    _startHistory();
    final saved = await _joining();
    if (saved == null) {
      _show(AddCodePhase.entering);
      return;
    }
    _attach(saved);
    _rejected = saved['rejection'] != null;
    _show(
      _rejected ? AddCodePhase.rejected : AddCodePhase.waiting,
      durable: _rejected,
    );
    _arm();
    await _advance(saved);
    _arm();
  });
  void _startHistory() {
    if (_history != null) return;
    final work = () async {
      try {
        await _recoverHistory();
        // log-hygiene: ignore AddAutoTrace.failed emits add_auto.read with the typed error and stable content-free code.
      } on Object catch (error) {
        final trace = AddAutoTrace(AddAutoOperation.read, AddAutoSide.joiner);
        trace.failed(error);
      }
    }();
    // Rejected receipts have independent fences and bounded reads. Neither
    // a slow history fetch nor its failure may delay a new foreground entry.
    _history = work.whenComplete(() => _history = null);
    unawaited(_history!);
  }

  Future<void> _recoverHistory() async {
    final history =
        (await local.readRecord()).snapshot?['r7RejectedJoins'] as List? ?? [];
    var handled = 0;
    for (final raw in history) {
      final saved = protocolMap(raw);
      if (handled >= 2) continue;
      final state = (await storeFor(saved['keyBinding']).readRecord()).snapshot;
      final op = state?['addAuto'];
      final refused =
          op?['state'] == 'refused' && op?['refusalErasurePending'] == true;
      if (op == null ||
          saved['rejection'] == null && !refused ||
          ['noncommitted', 'rejected_commit'].contains(op['state']) ||
          !refused &&
              now() >= (op['expires'] as int) + 600000 &&
              op['cancelRecovery'] == null) {
        continue;
      }
      handled++;
      final reader = TrustedAddAutoJoiner(
        local: local,
        storeFor: storeFor,
        keysFor: keysFor,
        relay: relay,
        connect: connect,
        install: install,
        removeRevokedBinding: removeRevokedBinding,
        readProfile: readProfile,
        now: now,
        automatic: false,
      );
      reader._attach(saved);
      reader._rejected = !refused;
      try {
        if (refused) {
          await reader._refused(protocolMap(op));
        } else {
          await reader._advance(saved);
        }
        // log-hygiene: ignore AddAutoTrace.failed emits the registered operation outcome, typed error and stable content-free code.
      } on Object catch (error) {
        final trace = AddAutoTrace(AddAutoOperation.read, AddAutoSide.joiner);
        trace.failed(error);
      } finally {
        await reader.close();
      }
    }
  }

  @override
  Future<void> submit(String input) => _run(() async {
    _flow.phase(AddAutoPhase.discovery);
    await TrustedAddCode.parse(input);
    if (await _joining() != null) protocolFail('work_busy');
    if (!relay.enabled) protocolFail('upgrade_required');
    final budget = AddCodeBudget(store: local, now: now);
    final submission = await budget.submit(input);
    _show(AddCodePhase.checking);
    final deadline = now() + 120000;
    var discovery = await relay.discover(input, now);
    // A reconnect temporarily hides grouped records until C's fresh readiness
    // ACKs reach the origin. Empty is not an authenticated wrong-code result.
    // Keep one submission and its original deadline; unsupported discovery
    // still falls back immediately and persistent emptiness remains bounded.
    for (final delay in const [
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 3),
    ]) {
      if (discovery.kind != 'empty' || now() >= deadline) break;
      addCodeEvent(
        AddCodeOperation.reconcile,
        'discovery_retry',
        side: 'joiner',
        pollInterval: delay,
      );
      await Future<void>.delayed(delay);
      if (_closed || _rejected) {
        await budget.finish(submission, AddCodeSubmissionOutcome.cancelled);
        protocolFail('intent_invalidated');
      }
      if (now() >= deadline) break;
      discovery = await relay.discover(input, now);
    }
    if (now() >= deadline) {
      discovery = const AddAutoDiscovery('deadline', 'pair_expired');
      final trace = AddAutoTrace(AddAutoOperation.discover, AddAutoSide.joiner);
      trace.discovery(discovery.kind, discovery.code);
    }
    final ticket = discovery.ticket;
    if (ticket == null) {
      // No accepted context or immutable packet exists yet. A transport
      // observation cannot establish an incorrect code. Admitted packet work
      // remains under its saved slot and never reaches this release boundary.
      final unknown =
          discovery.kind == 'timeout' || discovery.kind == 'transport_failure';
      await budget.finish(
        submission,
        discovery.permitsLegacy || unknown
            ? AddCodeSubmissionOutcome.cancelled
            : AddCodeSubmissionOutcome.unsuccessful,
      );
      if (discovery.permitsLegacy) {
        throw AddAutoDiscoveryFallback(discovery.code!);
      }
      _show(
        AddCodePhase.unavailable,
        terminal: true,
        outcome: unknown ? AddCodeOutcome.timedOut : AddCodeOutcome.refused,
      );
      return;
    }
    if (_rejected) protocolFail('intent_invalidated');
    final keyBinding = 'gw-ada-${hex(randomBytes(16))}';
    final joining = {
      'keyBinding': keyBinding,
      'group': ticket['group_id'],
      'codeHash': await TrustedAddAuto.hash(
        (await TrustedAddCode.parse(input))['canonical'],
      ),
      'ticket': ticket,
      'submission': submission.id,
      'locator': submission.locator,
      'rejection': null,
      'terminal': false,
    };
    // This is the scan/typed-submit witness, durable before selecting a packet.
    await local.transaction((s) async {
      if (s['r7Joining'] != null || s['joining'] != null) {
        protocolFail('work_busy');
      }
      if (_rejected) protocolFail('intent_invalidated');
      s['r7Joining'] = joining;
    });
    _attach(joining);
    AddCodeDeadline.create(
      '${_session!.deadlineNamespace}_${ticket['group_id']}',
      ticket['issued'],
      ticket['expires'],
      now,
    );
    _arm();
    final device = await _keys!.create();
    if (_rejected) protocolFail('intent_invalidated');
    AddCodeDeadline.recover(
      '${_session!.deadlineNamespace}_${ticket['group_id']}',
      ticket['expires'],
      now,
    ).requireLive();
    await _session!.select(ticket, device);
    await local.transaction((s) async {
      s['r7Joining'].remove('ticket');
    });
    _show(AddCodePhase.waiting);
    _arm();
    await _advance((await _joining())!, initialAdmission: true);
  });
  Future<void> _advance(
    Map<String, dynamic> joining, {
    bool initialAdmission = false,
  }) async {
    if (joining['localDisposition'] == 'unexposed') {
      _show(AddCodePhase.unavailable, terminal: true);
      return;
    }
    final record = await _store!.readRecord();
    if (record.snapshot?['addAuto'] == null && joining['ticket'] != null) {
      // A crash after saving intent/keys but before packet selection does not
      // replace the attempt or its deadline. select rereads any uncertain write.
      final ticket = protocolMap(joining['ticket']);
      if (_rejected ||
          !relay.enabled ||
          AddCodeDeadline.recover(
                '${_session!.deadlineNamespace}_${ticket['group_id']}',
                ticket['expires'],
                now,
              ).remaining <=
              Duration.zero) {
        await traceAddAuto(
          AddAutoOperation.negotiate,
          AddAutoSide.joiner,
          () => local.transaction((s) async {
            s['r7Joining']['creationDisabled'] = true;
            s['r7Joining']['localDisposition'] = 'unexposed';
            s['r7Joining']['terminal'] = true;
            s['r7Joining'].remove('ticket');
          }),
          phase: AddAutoPhase.recovery,
          degradedOutcome: AddAutoFailure.pairExpired,
        );
        _show(AddCodePhase.unavailable, terminal: true);
        return;
      }
      await _session!.select(
        protocolMap(joining['ticket']),
        await _keys!.create(),
      );
    }
    var op = await _op();
    if (op['terminalErasurePending'] == true && op['groupTerminal'] == null) {
      await _eraseProvisional(op);
      op = await _op();
    }
    if (await _refused(op) || await _groupTerminated(op)) return;
    // A fresh live submit goes straight to its exact ticket admission. Public
    // group-terminal observation is recovery, not a prerequisite for exposing
    // the first packet; every retry/restart still observes before replay.
    if (op['request'] == null &&
        (!initialAdmission || _rejected) &&
        await _observeGroupTerminal(op)) {
      return;
    }
    if (op['state'] == 'paired') {
      await _install(joining);
      return;
    }
    if (['noncommitted', 'membership_superseded'].contains(op['state'])) {
      await _finishJoining(op['group'] as String);
      _show(AddCodePhase.unavailable, terminal: true);
      return;
    }
    if (now() >= (op['expires'] as int) + 600000) {
      await _session!.disableCreation(reason: AddAutoFailure.pairExpired);
      await _session!.expireTicketRecovery();
      AddAutoTrace(
        AddAutoOperation.read,
        AddAutoSide.joiner,
        phase: AddAutoPhase.recovery,
      ).degrade(AddAutoFailure.outcomeUnknown);
      _show(AddCodePhase.unknown);
      _refresh?.close();
      return;
    }
    if (!relay.enabled) {
      await _session!.disableCreation();
      op = await _op();
    }
    if (AddCodeDeadline.recover(
              '${_session!.deadlineNamespace}_${op['group']}',
              op['expires'],
              now,
            ).remaining <=
            Duration.zero &&
        op['creationDisabled'] != true) {
      await _session!.reconcileOnly();
      op = await _op();
    }
    if ((op['terminalAnchor'] == null ||
            !_rejected &&
                op['fence'] == null &&
                now() < (op['expires'] as int)) &&
        op['request'] == null &&
        (op['packet'] != null || op['cancelRecovery'] != null)) {
      final generation = (op['intent'] ?? (op['generation'] as int) - 1) as int;
      await _retrieveTicketContext(op, generation);
      op = await _op();
      if (await _refused(op) || await _groupTerminated(op)) return;
    }
    if (_rejected || op['fence'] != null || op['creationDisabled'] == true) {
      if (_rejected && op['fence'] == null) {
        await _session!.reject(op['generation']);
      }
      if (!_rejected && op['fence'] == null) {
        await _session!.reconcileOnly(
          reason: relay.enabled
              ? AddAutoFailure.pairExpired
              : AddAutoFailure.upgradeRequired,
        );
      }
      op = await _op();
      await _sendCancellation(op);
      await _read();
      return;
    }
    if (op['observeBeforeReplay'] == true) {
      await _read();
      op = await _op();
      if ([
        'paired',
        'noncommitted',
        'membership_superseded',
        'rejected_commit',
      ].contains(op['state'])) {
        return;
      }
    }
    final generation = op['generation'] as int;
    _flow.phase(AddAutoPhase.chain);
    // The final prefix can persist while its native ACK is lost. Reverify that
    // saved chain before nonce creation rather than requesting beyond the head.
    if (op['hello'] == null && op['chainComplete'] == true) {
      await _session!.ticketResult(
        protocolMap(op['result']),
        (op['chainPrefix'] as List).map(protocolMap).toList(),
        generation,
      );
      op = await _op();
    }
    if (op['result'] == null) {
      await _read();
      return;
    }
    // Six total exchanges include transient refusals. Unknown retries reuse
    // the saved request. No ordinary ListFetch or new device nonce is used.
    for (var page = 0; op['hello'] == null && page < 6; page++) {
      final saved = await _session!.chainRequest(generation);
      final socket = await _connect(op);
      socket.send(saved);
      final incoming = await _next('chain_result', op);
      final complete = await _session!.chainPage(
        protocolMap(incoming['body']),
        generation,
        frame: protocolMap(incoming['frame']),
      );
      op = await _op();
      if (complete) break;
      if (op['chainRefusal'] != null) {
        await _store!.transaction(
          (s) async => s['addAuto']['observeBeforeReplay'] = true,
        );
        await _read();
        return;
      }
    }
    if (op['hello'] == null) return;
    if (op['submission'] == null) {
      _flow.phase(AddAutoPhase.proof);
      final socket = await _connect(op);
      _send(
        socket,
        await _session!.pairPacket(
          'hello',
          protocolMap(op['hello']),
          generation,
        ),
      );
      // The local label lookup is independent of the connector challenge.
      // Future.wait also observes either error while the other is outstanding.
      final inputs = await Future.wait<Object>([
        _next('challenge', op),
        readProfile(),
      ]);
      final challenge = protocolMap(inputs[0]);
      final profile = inputs[1] as LocalDeviceProfile;
      final submission = await _session!.accept(
        protocolMap(challenge['body']),
        profile.name,
        profile.platform,
        generation,
      );
      // Keep the unresolved read identity. Its verified result can carry the
      // committed transcript without opening a competing endpoint request.
      await _session!.evidenceRequest(generation);
      _send(
        socket,
        await _session!.pairPacket('accept', submission, generation),
      );
      op = await _op();
      _flow.phase(AddAutoPhase.approval);
    }
    if (_reader == null) {
      final socket = await _connect(op);
      for (final operation in ['hello', 'accept']) {
        final saved = op['pairPackets']?[operation]?['frame'];
        if (saved != null) _send(socket, protocolMap(saved));
      }
      _reader = _listen(socket, op);
      unawaited(
        _reader!.whenComplete(() {
          _reader = null;
        }),
      );
    }
    await _read();
  }

  // Exact admitted packet retries establish read context during rollback;
  // every positive chain/nonce/proof gate remains below the durable fence.
  Future<void> _retrieveTicketContext(
    Map<String, dynamic> op,
    int generation,
  ) async {
    if (!await _store!.transaction(
      (s) async => takeAddCodeTicketRead(protocolMap(s['addAuto'])),
    )) {
      return;
    }
    final recovery = protocolMap(op['cancelRecovery'] ?? op);
    // HTTP admits and waits in one exchange. A separate socket upgrade delays
    // admission without adding authority; retries still debit the saved group.
    final reply = await relay.ticket(protocolMap(recovery['packet']));
    if (reply['type'] == 'add_auto_packet_terminal') {
      await _session!.groupTerminal(reply, generation);
      return;
    }
    if (reply['pending'] == true) {
      await _store!.transaction((s) async {
        final saved = protocolMap(s['addAuto']);
        if (saved['group'] != op['group'] ||
            saved['generation'] != op['generation'] ||
            saved['groupTerminal'] != null) {
          protocolFail('intent_invalidated');
        }
        saved['packetDisposition'] = 'admitted';
      });
      return;
    }
    final packet = protocolMap(reply['packet']);
    final ctx = TrustedAddAuto.ticketHpkeContext(
      'result',
      await TrustedAddAuto.hash(recovery['ticket']),
      protocolMap(recovery['packet']['header']),
    );
    final result = unpadAddCode(
      await hpkeOpen(
        await _keys!.recipient(),
        unhex(packet['enc']),
        ctx['info']!,
        ctx['aad']!,
        unhex(packet['ciphertext']),
      ),
      32768,
    );
    if (protocolMap(result['body']).containsKey('state')) {
      await _session!.ticketRefusal(
        result,
        generation,
        await _keys!.recipient(),
      );
      return;
    }
    await _session!.saveTicketContext(result, generation);
    await _session!.evidenceRequest(generation);
  }

  Future<bool> _observeGroupTerminal(Map<String, dynamic> op) async {
    if (op['terminalAnchor'] == null ||
        now() >= (op['expires'] as int) + 600000) {
      return false;
    }
    if (!await _store!.transaction(
      (s) async => takeAddCodeStatusRead(
        protocolMap(s['addAuto']),
        'joiner',
        idle: _refresh?.idleRead ?? false,
        idleInterval: const Duration(seconds: 5),
      ),
    )) {
      return false;
    }
    if (_rejected && op['withdrawal'] != null) {
      await _sendCancellation(op);
      op = await _op();
      if (await _groupTerminated(op)) return true;
    }
    final generation = op['generation'] as int;
    final result = await relay.terminal(
      protocolMap(op['terminalAnchor']['packet']),
    );
    if (result['pending'] == true) {
      _refresh?.retryQueued();
      return false;
    }
    await _session!.groupTerminal(result, generation);
    return _groupTerminated(await _op());
  }

  Future<bool> _eraseProvisional(Map<String, dynamic> op) async {
    final trace = AddAutoTrace(AddAutoOperation.cleanup, AddAutoSide.joiner);
    try {
      if ((await _keys!.store.readRecord()).state !=
          ProtocolRecordState.retired) {
        await _keys!.retire();
      }
      // Selection can commit before its duplicate intent Ticket is removed.
      // Keep the erasure journal pending until that crash window is clean too.
      await local.transaction((s) async {
        if (s['r7Joining']?['group'] == op['group']) {
          s['r7Joining'].remove('ticket');
        }
        for (final row in s['r7RejectedJoins'] as List? ?? []) {
          if (row['group'] == op['group']) row.remove('ticket');
        }
      });
      await _store!.transaction((s) async {
        final saved = protocolMap(s['addAuto']);
        if (saved['group'] != op['group'] ||
            saved['terminalErasurePending'] != true) {
          protocolFail('receipt_mismatch');
        }
        saved['terminalErasurePending'] = false;
      });
      trace.finish();
      return true;
      // log-hygiene: ignore AddAutoTrace.failed reports cleanup with a typed error and stable code; the durable erasure journal retries independently of public observation.
    } on Object catch (error) {
      trace.failed(error);
      return false;
    }
  }

  Future<bool> _groupTerminated(Map<String, dynamic> op) async {
    if (op['groupTerminal'] == null) return false;
    _projectGroupTerminal(op);
    _terminalCleanupPending =
        op['terminalErasurePending'] == true && !await _eraseProvisional(op);
    await _finishJoining(op['group'] as String);
    if (_terminalCleanupPending) {
      _arm();
      _refresh?.retryQueued();
    } else {
      _refresh?.close();
    }
    return true;
  }

  void _projectGroupTerminal(Map<String, dynamic> op) {
    final proof = protocolMap(op['groupTerminal']);
    final terminal = proof['type'] == 'add_auto_packet_terminal'
        ? proof['body']
        : proof['notice']['body'];
    _show(
      AddCodePhase.cancelled,
      terminal: true,
      endReason: terminal['state'] == 'expired'
          ? AddCodeEndReason.ownerExpired
          : AddCodeEndReason.peerEnded,
    );
  }

  Future<bool> _refused(Map<String, dynamic> op) async {
    if (op['state'] != 'refused' || op['ticketRefusal'] == null) return false;
    AddAutoTrace(
      AddAutoOperation.ticket,
      AddAutoSide.joiner,
      phase: AddAutoPhase.refusalVerified,
    ).finish('refused');
    _show(
      AddCodePhase.unavailable,
      terminal: true,
      outcome: AddCodeOutcome.refused,
      endReason: AddCodeEndReason.codeAlreadyUsed,
    );
    _refresh?.close();
    final trace = AddAutoTrace(
      AddAutoOperation.cleanup,
      AddAutoSide.joiner,
      phase: AddAutoPhase.refusalVerified,
    );
    try {
      if (op['refusalErasurePending'] == true) {
        if ((await _keys!.store.readRecord()).state !=
            ProtocolRecordState.retired) {
          await _keys!.retire();
        }
        await _store!.transaction((s) async {
          final saved = protocolMap(s['addAuto']);
          if (saved['group'] != op['group'] || saved['state'] != 'refused') {
            protocolFail('receipt_mismatch');
          }
          saved['refusalErasurePending'] = false;
        });
      }
      await local.transaction((s) async {
        if (s['r7Joining']?['group'] == op['group']) {
          s['r7Joining']['terminal'] = true;
        }
      });
      trace.finish();
      // log-hygiene: ignore AddAutoTrace.failed reports cleanup.failed with typed error and stable code; durable refusal remains terminal while its erasure journal is retried.
    } on Object catch (error) {
      trace.failed(error);
    }
    return true;
  }

  Future<void> _finishJoining(String group) => local.transaction((s) async {
    if (s['r7Joining']?['group'] == group) {
      s['r7Joining']['terminal'] = true;
    }
    for (final row in s['r7RejectedJoins'] as List? ?? []) {
      if (row['group'] == group) row['terminal'] = true;
    }
  });

  Future<void> _read() async {
    var op = await _op();
    if (op['request'] == null) {
      if (op['terminalAnchor'] != null) {
        await _observeGroupTerminal(op);
        return;
      }
      // Saved operations from before the committed terminal signer keep their
      // existing exact result recovery. They cannot authenticate a new notice.
      if (op['cancelRecovery'] == null ||
          now() >= (op['expires'] as int) + 600000) {
        return;
      }
      await _retrieveTicketContext(op, (op['generation'] as int) - 1);
      op = await _op();
      if (await _refused(op) || op['request'] == null) return;
    }
    if (now() >= (op['expires'] as int) + 600000) {
      await _session!.expireTicketRecovery();
      _refresh?.close();
      return;
    }
    final generation = (op['intent'] ?? (op['generation'] as int) - 1) as int;
    final request = await _session!.evidenceRequest(generation);
    final pushed = op['notices']?['evidence']?['body'];
    final hasPush =
        pushed != null &&
        canonicalString(pushed['body']['request']) ==
            canonicalString(request['body']);
    final evidence = hasPush
        ? protocolMap(pushed)
        : await trustedAddAutoEvidenceReader.read(
            store: _store!,
            request: request,
            side: 'joiner',
            acceptPushedEvidence: true,
            idle: _refresh?.idleRead ?? false,
            idleInterval: const Duration(seconds: 5),
            fetch: () async {
              final recipient = await _keys!.recipient();
              return openTrustedAddAutoEvidence(
                request,
                await relay.evidence(
                  op['request']['body']['binding'],
                  request,
                  // This endpoint has no runtime tick/commit dependency. Keep
                  // its one exact read open for the relay's terminal push rather
                  // than waiting through the queued-retrieval backoff.
                  waitMs: 25000,
                ),
                recipient: recipient,
                connectorSign: op['publicQr']['connector_sign'],
              );
            },
          );
    if (evidence == null) {
      _refresh?.retryQueued();
      return;
    }
    _refresh?.queuedReadComplete();
    final outcome = await _session!.evidence(evidence, generation);
    if (outcome == 'committed') {
      await _install((await _joining())!);
    } else if ([
      'noncommitted',
      'local_rejected',
      'membership_superseded',
    ].contains(outcome)) {
      await _finishJoining(op['group'] as String);
      _show(
        _rejected ? AddCodePhase.rejected : AddCodePhase.unavailable,
        durable: _rejected,
        terminal: true,
      );
      _refresh?.close();
    }
  }

  Future<void> _install(Map<String, dynamic> joining) async {
    _flow.phase(AddAutoPhase.commit);
    final op = await _op();
    if (_rejected || op['fence'] != null || op['state'] != 'paired') {
      protocolFail('local_rejected');
    }
    final binding = op['request']['body']['binding'] as String;
    var target = storeFor(binding);
    final old = await target.readRecord();
    if (old.snapshot?['mode'] == 'e2e_v1' &&
        old.snapshot?['addAuto']?['group'] == op['group']) {
      final saved = old.snapshot!;
      if (saved['list']['body']['epoch'] >
          op['committedEvidence']['body']['list']['body']['epoch']) {
        // The installed membership is newer than this enrollment receipt.
        // Its rotation/revocation must never be overwritten by provisional B.
        final own = (saved['list']['body']['devices'] as List).where(
          (d) =>
              d['id'] == op['device']['id'] &&
              d['sign_key'] == op['device']['sign_key'],
        );
        _show(
          own.isEmpty ? AddCodePhase.unavailable : AddCodePhase.added,
          terminal: true,
        );
        _refresh?.close();
        return;
      }
      if (joining['terminal'] == true) {
        await target.requireAddCodeAdmission(saved);
        _show(AddCodePhase.added);
        _refresh?.close();
        return;
      }
    }
    if (old.snapshot?['mode'] == 'e2e_v1' &&
        old.snapshot?['addAuto']?['group'] != op['group']) {
      final prior = await keysFor(binding).publicDevice();
      if ((op['chain'].last['body']['devices'] as List).any(
        (d) => d['id'] == prior['id'],
      )) {
        protocolFail('pair_used');
      }
      await removeRevokedBinding(binding);
      target = storeFor(binding);
    }
    if ((await target.readRecord()).state == ProtocolRecordState.retired) {
      await target.replaceRetiredForAddCode(op['offerHash']);
      target = storeFor(binding);
    }
    _target = target;
    await local.transaction((s) async {
      if (_rejected ||
          s['r7Joining']['rejection'] != null ||
          s['r7Joining']['group'] != op['group']) {
        protocolFail('local_rejected');
      }
      await _store!.transaction((source) async {
        await _store!.requireAddCodeAdmission(source);
        await target.transaction((destination) async {
          if (_rejected) protocolFail('local_rejected');
          if (destination['mode'] != null &&
              destination['addAuto']?['group'] != op['group']) {
            protocolFail('pair_used');
          }
          destination.clear();
          destination.addAll(source);
          await target.requireAddCodeAdmission(destination);
        });
      });
    });
    await install(target, _keys!, op['publicQr']['url']);
    if (_rejected) protocolFail('local_rejected');
    await local.transaction((s) async {
      s['r7Joining']['terminal'] = true;
      s['r7Joining']['binding'] = binding;
    });
    await AddCodeBudget(store: local, now: now).finish(
      AddCodeSubmission(id: joining['submission'], locator: joining['locator']),
      AddCodeSubmissionOutcome.completed,
    );
    _show(AddCodePhase.added);
    _refresh?.close();
    await _socket?.close();
    _socket = null;
  }

  @override
  Future<void> check() {
    if (_working != null) _checkQueued = true;
    return _run(() async {
      final saved = await _joining();
      if (saved != null) {
        _attach(saved);
        await _advance(saved);
        _arm();
      }
    });
  }

  @override
  Future<void> reject({required bool mismatch}) async {
    _rejected = true;
    _store?.blockAddAuto();
    _target?.blockAddAuto();
    await traceAddAuto(AddAutoOperation.cancel, AddAutoSide.joiner, () async {
      await local.transaction((s) async {
        s['r7Joining']?['rejection'] = 'user_cancelled';
      });
      Map<String, dynamic>? cancellation;
      if (_session != null &&
          (await _store!.readRecord()).snapshot?['addAuto'] != null) {
        final op = await _op();
        await _session!.reject(op['generation']);
        cancellation = await _op();
        if (cancellation['terminalErasurePending'] == true) {
          await _eraseProvisional(cancellation);
        }
      }
      _show(AddCodePhase.rejected, durable: true);
      // The exact cancel is already fenced and durable. Deliver it on the
      // independent Pair socket while a terminal HTTP read may still be held.
      if (cancellation != null) await _sendCancellation(cancellation);
      _refresh?.notice();
    });
  }

  Future<void> _sendCancellation(Map<String, dynamic> op) async {
    if (op['cancelPacket'] == null && op['withdrawal'] == null) return;
    final trace = AddAutoTrace(AddAutoOperation.cancel, AddAutoSide.joiner);
    try {
      if (op['cancelPacket'] == null) {
        final result = await relay.withdraw(protocolMap(op['withdrawal']));
        if (result['pending'] != true) {
          await _session!.groupTerminal(result, op['generation'] as int);
          await _groupTerminated(await _op());
        }
      } else {
        final socket = await _connect(op);
        _send(socket, protocolMap(op['cancelPacket']));
      }
      trace.finish();
      // log-hygiene: ignore AddAutoTrace.failed emits the registered operation outcome, typed error and stable content-free code.
    } on Object catch (error) {
      trace.failed(error);
      await _socket?.close();
      _socket = null;
    }
  }

  @override
  Future<void> newCode() async {
    if (_working != null) await _working;
    final joining = await _joining();
    if (joining != null) {
      if (joining['terminal'] != true &&
          joining['rejection'] == null &&
          view.endReason != AddCodeEndReason.codeAlreadyUsed) {
        await reject(mismatch: false);
      }
      await local.transaction((s) async {
        final history = List<dynamic>.from(s['r7RejectedJoins'] as List? ?? []);
        if (history.length >= 1024) protocolFail('limit_exceeded');
        history.add(s.remove('r7Joining'));
        s['r7RejectedJoins'] = history;
      });
    }
    final budget = AddCodeBudget(store: local, now: now);
    final pending = await budget.pending();
    if (pending != null) {
      await budget.finish(pending, AddCodeSubmissionOutcome.cancelled);
    }
    await close();
  }

  @override
  Future<void> presented() async {}
  @override
  Future<void> match() => traceAddAuto(
    AddAutoOperation.proof,
    AddAutoSide.joiner,
    () async => protocolFail('forbidden'),
  );
  @override
  void setForeground(bool visible) {
    _foreground = visible;
    _refresh?.setForeground(visible);
  }

  @override
  Future<void> close() async {
    _closed = true;
    _refresh?.close();
    await _witnessLoss?.cancel();
    await _socket?.close();
    await _reader;
  }
}
