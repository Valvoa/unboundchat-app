// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../features/e2e/application/add_code_controller.dart';
import '../../features/e2e/application/devices_controller.dart';
import 'add_code_deadline.dart';
import 'add_code_diagnostics.dart';
import 'add_code_session.dart';
import 'add_code_refresh.dart';
import 'add_code_survivor.dart';
import 'protocol/protocol.dart';
import 'protocol/trusted_add_code.dart';

part 'add_code_owner_grouped.dart';

/// All App operations and public frames use the existing serialized gateway.
abstract interface class AddCodeOwnerPort {
  Future<E2eAddAuthority> authority();
  Future<Map<String, dynamic>> offer(Map<String, dynamic> request);
  Future<Map<String, dynamic>> request(
    String operation,
    Map<String, dynamic> body,
  );
  Future<Map<String, dynamic>> frame(Map<String, dynamic> frame);
  Future<E2eDeviceChange> continueMembership(
    String pairId,
    Map<String, dynamic> device,
    Future<void> Function() authorize,
  );
}

/// Optional, explicitly negotiated transport support. Legacy ports continue
/// using the unchanged read/retry path.
abstract interface class AddCodeOwnerPushPort {
  bool get ownerPassSupported;
  Future<void> queueApproval(Map<String, dynamic> approval);
}

/// A's saved offer remains authoritative throughout publication and recovery.
/// Closing its page never cancels an approval whose outcome is unknown.
final class AddCodeOwner implements AddCodeActions, AddCodeForegroundActions {
  AddCodeOwner({
    required this.store,
    required this.keys,
    required this.journal,
    required this.port,
    required this.origin,
    int Function()? now,
    this.monotonicNow,
    this.automatic = true,
  }) : now = now ?? (() => DateTime.now().millisecondsSinceEpoch);
  final SecureProtocolStore store, journal;
  final BindingKeys keys;
  final AddCodeOwnerPort port;
  final String origin;
  final int Function() now;
  final int Function()? monotonicNow;
  final bool automatic;
  AddCodeDeadline? _deadline;
  AddCodeSession? _session;
  Timer? _displayTimer;
  AddCodeRefresh? _refresh;
  StreamSubscription<void>? _delivery;
  StreamSubscription<void>? _reconnections;
  StreamSubscription<Map<String, dynamic>>? _evidence;
  Future<void>? _membership;
  Completer<void> _terminalObserved = Completer<void>();
  String? _membershipAction;
  Map<String, dynamic>? _membershipEvidence;
  Future<Map<String, dynamic>>? _approvalRequest;
  String? _approvalAction;
  bool _hasEvidence = false;
  bool _catchUpRequired = false;
  StreamSubscription<AddCodeDeadline>? _witnessLoss;
  String? _refreshPair;
  int _statusHints = 0, _observedStatusHints = 0;
  bool _refreshPending = false;
  bool _checking = false, _closed = false, _rejecting = false;
  bool? _publicationPossible;
  Future<void>? _reconciliation, _rejection;
  Future<Map<String, dynamic>>? _cancelRequest;
  String? _cancelAction;
  bool _localRejectionDurable = false, _foreground = false;
  bool _cancelPending = false;

  @override
  void setForeground(bool visible) {
    _foreground = visible;
    _refresh?.setForeground(visible);
  }

  Future<Map<String, dynamic>> _cancelRemote(Map<String, dynamic> saved) {
    final action = saved['request']['request']['clientActionId'] as String;
    if (_cancelAction != action) {
      _cancelAction = action;
      _cancelRequest = null;
    }
    return _cancelRequest ??= () async {
      _cancelPending = true;
      try {
        return await port.request('trusted_add_cancel', {
          'clientActionId': action,
          'pair_id': _qr(saved)['pair_id'],
          'reason': saved['rejection'] ?? 'user_cancelled',
        });
      } on Object {
        // The caller logs the unknown outcome. Retry this exact saved action;
        // expiry has no explicit rejection branch to recover a cached failure.
        if (_cancelAction == action) _cancelRequest = null;
        rethrow;
      } finally {
        _cancelPending = false;
      }
    }();
  }

  int _offerGeneration = 0;
  @override
  void Function() onChanged = () {};
  @override
  AddCodeView view = const AddCodeView(AddCodePhase.creating);

  int? _stageStarted, _sessionStarted;

  void _show(
    AddCodePhase phase, {
    String? code,
    String? sas,
    String? device,
    String? waitingFor,
    AddCodeEndReason? endReason,
  }) {
    if (_closed) return;
    final terminal = {
      AddCodePhase.added,
      AddCodePhase.addedBeforeCancel,
      AddCodePhase.cancelled,
    }.contains(phase);
    if (terminal) {
      _deadline?.complete();
      _refresh?.close();
    }
    final timestamp = now();
    _sessionStarted ??= timestamp;
    _stageStarted ??= timestamp;
    final stageElapsed = Duration(milliseconds: timestamp - _stageStarted!);
    if (view.phase != phase) _stageStarted = timestamp;
    view = AddCodeView(
      phase,
      code: terminal || _rejecting ? '' : code ?? view.code,
      sas: terminal || _rejecting ? '' : sas ?? view.sas,
      remaining: _deadline?.remaining ?? Duration.zero,
      deviceId: device ?? view.deviceId,
      endReason: endReason,
      localRejectionDurable: _localRejectionDurable,
      outcome: phase == AddCodePhase.unknown && _deadline?.expired == true
          ? AddCodeOutcome.timedOut
          : null,
    );
    addCodeEvent(
      AddCodeOperation.reconcile,
      phase.name,
      error: view.outcome == AddCodeOutcome.timedOut
          ? TimeoutException('add_code_consent_expired')
          : null,
      side: 'owner',
      outcome: view.outcome.name,
      waitingFor:
          waitingFor ??
          switch (phase) {
            AddCodePhase.showingCode => 'redemption',
            AddCodePhase.checking => 'ticket',
            AddCodePhase.comparingWaiting => 'joiner_comparison',
            AddCodePhase.comparing => 'local_comparison',
            AddCodePhase.waiting ||
            AddCodePhase.unknown => 'membership_receipt',
            _ => 'none',
          },
      stageElapsed: stageElapsed,
      sessionElapsed: Duration(milliseconds: timestamp - _sessionStarted!),
      remaining: view.remaining,
    );
    if (endReason != null) {
      addCodeEvent(
        AddCodeOperation.reconcile,
        endReason.name,
        side: 'owner',
        outcome: view.outcome.name,
      );
    }
    onChanged();
  }

  // This receipt is retained only after signature and offer correlation checks.
  // A spent countdown or lost consent witness cannot identify the remote result.
  AddCodeEndReason? _endReason(dynamic terminal) =>
      switch ((terminal?['body']?['state'], terminal?['body']?['reason'])) {
        ('expired', _) || (_, 'pair_expired') => AddCodeEndReason.ownerExpired,
        ('cancelled', 'user_cancelled' || 'sas_mismatch') =>
          AddCodeEndReason.peerEnded,
        _ => null,
      };

  Future<Map<String, dynamic>> _saved() async =>
      protocolMap((await store.readSnapshot())['addCodeOwner']);
  Map<String, dynamic> _qr(Map<String, dynamic> saved) => protocolMap(
    saved['qr'] ?? saved['offer']['body']['invitation']['body']['qr'],
  );

  static (String, String, int, String) _mailboxEndpoint(String value) {
    // Uri.parse removes dot segments and decodes unreserved escapes. Check the
    // original path against the mailbox contract before those aliases vanish.
    final address = RegExp(
      r'^(?:https|wss)://([^/?#]+)/e2e/v1$',
    ).firstMatch(value);
    final u = Uri.tryParse(value);
    if (address == null ||
        address.group(1)!.contains('@') ||
        u == null ||
        !['https', 'wss'].contains(u.scheme) ||
        !u.hasAuthority ||
        u.host.isEmpty ||
        u.host.contains('%') ||
        u.hasQuery ||
        u.hasFragment ||
        u.path != '/e2e/v1') {
      protocolFail('scope_mismatch');
    }
    // Uri already erases WSS :0. Read an explicit port from the original
    // authority before scheme mapping or default-port serialization can lose it.
    final explicitPort = RegExp(r':([0-9]*)$').firstMatch(address.group(1)!);
    final port = explicitPort == null
        ? 443
        : int.tryParse(explicitPort.group(1)!);
    if (port == null || port < 1 || port > 65535) {
      protocolFail('scope_mismatch');
    }
    return (
      u.scheme == 'https' ? 'wss' : u.scheme,
      u.host.toLowerCase(),
      port,
      u.path,
    );
  }

  void _arm() {
    if (!automatic || _closed) return;
    _witnessLoss ??= AddCodeDeadline.losses.listen((deadline) {
      if (!identical(_deadline, deadline) || _closed || view.isTerminal) return;
      _statusHints++;
      addCodeEvent(
        AddCodeOperation.reconcile,
        'consent_refresh',
        side: 'owner',
      );
      _refresh?.notice();
    });
    _displayTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (_closed || view.isTerminal) return;
      _deadline?.checkWitness();
      if (view.phase != AddCodePhase.showingCode) return;
      view = AddCodeView(
        view.phase,
        code: view.code,
        sas: view.sas,
        remaining: _deadline?.remaining ?? Duration.zero,
        deviceId: view.deviceId,
      );
      onChanged();
    });
    _refresh ??= AddCodeRefresh(refresh: check, side: 'owner')
      ..setForeground(_foreground)
      ..start();
  }

  void _watchPair(String pair, String recipient) {
    if (!automatic || _refreshPair == pair) return;
    _refreshPair = pair;
    _hasEvidence =
        port is AddCodeOwnerPushPort &&
        (port as AddCodeOwnerPushPort).ownerPassSupported;
    _statusHints = _observedStatusHints = 0;
    unawaited(_delivery?.cancel());
    unawaited(_evidence?.cancel());
    unawaited(_reconnections?.cancel());
    _catchUpRequired = false;
    _refresh?.close();
    _refresh = AddCodeRefresh(refresh: check, side: 'owner')
      ..setForeground(_foreground)
      ..expectPeer();
    _delivery = AddCodeDelivery.watch(store.binding, pair, recipient: recipient)
        .listen((_) {
          _statusHints++;
          addCodeEvent(
            AddCodeOperation.reconcile,
            'delivery_refresh',
            side: 'owner',
          );
          _refresh!.notice();
        });
    _evidence = AddCodeDelivery.evidence(store.binding, pair).listen((status) {
      _hasEvidence = true;
      if (_membership != null &&
          status['state'] == 'staging' &&
          status['missing_survivors'] is List &&
          (status['missing_survivors'] as List).isEmpty) {
        _membershipEvidence = status;
      }
      addCodeEvent(
        AddCodeOperation.reconcile,
        'evidence_received',
        side: 'owner',
      );
      unawaited(_receiveEvidence(status));
    });
    _reconnections = AddCodeDelivery.reconnections(store.binding, pair).listen((
      _,
    ) {
      _catchUpRequired = true;
      addCodeEvent(
        AddCodeOperation.reconcile,
        'reconnect_catch_up',
        side: 'owner',
      );
      _refresh?.notice();
    });
  }

  Future<void> _receiveEvidence(Map<String, dynamic> evidence) async {
    final generation = _offerGeneration;
    bool current() => !_closed && _offerGeneration == generation;
    try {
      final saved = await _saved();
      final op = (await store.readSnapshot())['addCode'];
      // Cancelling the stream does not join an async listener already reading
      // storage. Its evidence still belongs to the offer that admitted it.
      if (!current()) {
        addCodeEvent(
          AddCodeOperation.reconcile,
          'status_superseded',
          side: 'owner',
        );
        return;
      }
      final status = evidence['state'] != null
          ? evidence
          : <String, dynamic>{
              'proof': op?['proof'],
              'readiness': op?['ready'],
              'comparison': op?['comparison'],
              'approval': op?['approval'],
              ...evidence,
            };
      if (await _observeStatus(status, saved, pushed: true) && current()) {
        await start();
      }
      // log-hygiene: ignore addCodeEvent owns evidence verification failures.
    } on Object catch (error) {
      addCodeEvent(
        AddCodeOperation.reconcile,
        'evidence_unavailable',
        error: error,
        side: 'owner',
      );
      if (current() && !view.isTerminal) _show(AddCodePhase.unknown);
    }
  }

  Future<bool> _takeRead() => store.transaction(
    (s) async => takeAddCodeStatusRead(
      protocolMap(s['addCodeOwner']),
      'owner',
      idle: _refresh?.idleRead == true,
      // Keep the short foreground observation clock without spending a ten-
      // minute allowance in two minutes. Hints and approval remain immediate.
      idleInterval: s['addCode']?['approval'] == null
          ? const Duration(seconds: 25)
          : Duration.zero,
      // Once peer comparison is verified, passive checks cannot consume the
      // eight reads needed after approval. Fresh hints can still reconcile a
      // peer cancellation while the owner is deciding.
      reserve:
          automatic &&
              view.phase == AddCodePhase.comparing &&
              _statusHints == _observedStatusHints
          ? 8
          : 0,
    ),
  );

  Future<Map<String, dynamic>> _submitApproval(Map<String, dynamic> approval) {
    final action = approval['body']['approval_action_id'] as String;
    if (_approvalAction != action) {
      _approvalAction = action;
      _approvalRequest = null;
    }
    return _approvalRequest ??= () async {
      try {
        return await port.request('trusted_add_approve', {
          'clientActionId': action,
          'approval': approval,
        });
      } on Object {
        // A catch-up observation owns retries of an unknown mutation. Keep a
        // successful response coalesced until this offer's action changes.
        _approvalRequest = null;
        rethrow;
      }
    }();
  }

  @override
  Future<void> start() async {
    addCodeEvent(AddCodeOperation.offer, 'started');
    try {
      final initial = await store.readSnapshot();
      var saved = initial['addCodeOwner'] as Map<String, dynamic>?;
      final rejection =
          (await journal.readRecord()).snapshot?['ownerRejection'];
      if (saved != null &&
          saved['state'] != 'terminal' &&
          rejection?['action'] ==
              saved['request']['request']['clientActionId']) {
        await store.transaction((s) async {
          s['addCodeOwner']['rejection'] = rejection['reason'];
          for (final field in ['code', 'ticket', 'record']) {
            s['addCodeOwner'].remove(field);
          }
        });
        saved = await _saved();
      }
      _publicationPossible = saved?['recordHash'] != null;
      if (saved?['state'] == 'terminal') {
        final op = initial['addCode'];
        _show(
          op?['result'] != null
              ? op['fence'] == null
                    ? AddCodePhase.added
                    : AddCodePhase.addedBeforeCancel
              : AddCodePhase.cancelled,
          device: op?['device']?['id'],
          endReason: op?['result'] == null
              ? _endReason(initial['addCodeTerminal'])
              : null,
        );
        if (saved?['cleanupPending'] == true) await _cleanup(saved!);
        return;
      }
      _rejecting = _rejecting || saved?['rejection'] != null;
      _localRejectionDurable = saved?['rejection'] != null;
      if (saved == null) {
        if (await port.authority() != E2eAddAuthority.allowed) {
          protocolFail('forbidden');
        }
        final code = await TrustedAddCode.generate();
        final parsed = await TrustedAddCode.parse(code);
        final device = await keys.publicDevice();
        final body = <String, dynamic>{
          'extension': 'trusted_add_code_v1',
          'revision': 6,
          'origin': Uri.parse(
            initial['mailbox']['url'],
          ).replace(scheme: 'https').origin,
          'locator': parsed['locator'],
          'record_id': hex(randomBytes(16)),
          'record_salt': hex(randomBytes(16)),
          'binding': store.binding,
          'requester': device['id'],
          'clientActionId': hex(randomBytes(16)),
          'epoch': initial['list']['body']['epoch'],
          'list_hash': initial['listHash'],
          'owner_key': initial['owner'],
          'admin': false,
        };
        final request = <String, dynamic>{
          'request': body,
          'owner_signature': hex(
            (await keys.sign(
              TrustedAddCode.signaturePayload('offer-request', body),
              owner: true,
            )).bytes,
          ),
        };
        await store.transaction((s) async {
          if (s['addCodeOwner'] != null || s['listHash'] != body['list_hash']) {
            protocolFail('work_busy');
          }
          s['addCodeOwner'] = {
            'request': request,
            'code': code,
            'predecessor': s['list'],
            'state': 'requesting',
            'statusReads': 0,
          };
          s['addCodeCreation'] ??= {
            'id': body['clientActionId'],
            'attempts': 0,
          };
          s['addCodeCreation']['attempts']++;
        });
        saved = await _saved();
        if (initial['addCodeCreation'] == null) {
          // Start the elapsed-time witness before an offer response can be
          // lost. A later response may shorten this budget, never recreate it.
          final issued = now();
          _deadline = AddCodeDeadline.create(
            body['clientActionId'],
            issued,
            issued + 600000,
            now,
            monotonicNow: monotonicNow,
          );
        }
      }
      if (saved['offer'] == null) {
        final response = await port.offer(protocolMap(saved['request']));
        await _saveOffer(response, saved);
        saved = await _saved();
      }
      final qr = _qr(saved);
      _watchPair(qr['pair_id'], saved['request']['request']['requester']);
      final creation = protocolMap(
        (await store.readSnapshot())['addCodeCreation'],
      );
      _deadline ??= AddCodeDeadline.recover(
        creation['id'],
        creation['expires'],
        now,
      );
      if (saved['capacity'] == true) {
        await _retryCapacity(saved);
        return;
      }
      if (_rejecting) {
        _arm();
        if (_cancelAction != saved['request']['request']['clientActionId']) {
          final status = await _cancelRemote(saved);
          await _observeStatus(status, saved);
        } else {
          // A lost cancellation reply is unknown. Read its winning outcome on
          // return instead of replaying a permanently cached failed future.
          _show(AddCodePhase.unknown);
          await check();
        }
        return;
      }
      if (saved['state'] == 'requesting' || saved['state'] == 'publishing') {
        _deadline!.requireLive();
        final record = saved['record'] == null
            ? await TrustedAddCode.sealRecord(
                saved['code'],
                protocolMap(saved['ticket']),
              )
            : protocolMap(saved['record']);
        final hash = await TrustedAddCode.hash(record);
        await store.transaction((s) async {
          s['addCodeOwner']['record'] = record;
          s['addCodeOwner']['recordHash'] = hash;
          s['addCodeOwner']['state'] = 'publishing';
        });
        // Persisted before sending: a lost acknowledgement may still publish.
        _publicationPossible = true;
        late Map<String, dynamic> ack;
        try {
          ack = await port.frame({'type': 'add_code_put', 'record': record});
        } on FormatException catch (error) {
          if (error.message != 'locator_capacity') rethrow;
          addCodeEvent(AddCodeOperation.offer, 'locator_full', error: error);
          await store.transaction((s) async {
            s['addCodeOwner']['capacity'] = true;
          });
          await _retryCapacity(await _saved());
          return;
        }
        exact(ack, ['type', 'locator', 'record_hash']);
        if (ack['type'] != 'add_code_stored' ||
            ack['locator'] != record['header']['locator'] ||
            ack['record_hash'] != hash) {
          protocolFail('scope_mismatch');
        }
        await store.transaction((s) async {
          s['addCodeOwner']['state'] = 'offered';
        });
      }
      _show(
        AddCodePhase.showingCode,
        code: (await TrustedAddCode.parse(saved['code']))['display'],
      );
      _arm();
      await check();
      // log-hygiene: ignore addCodeEvent emits the typed error and stable code at this boundary.
    } on Object catch (error) {
      addCodeEvent(AddCodeOperation.offer, 'unavailable', error: error);
      _show(
        _publicationPossible == false
            ? AddCodePhase.unavailable
            : AddCodePhase.unknown,
      );
      _arm();
    }
  }

  Future<void> _saveOffer(
    Map<String, dynamic> response,
    Map<String, dynamic> saved,
  ) async {
    exact(response, ['offer', 'ticket']);
    final offer = protocolMap(response['offer']);
    final ticket = protocolMap(response['ticket']);
    final request = protocolMap(saved['request']['request']);
    final i = protocolMap(offer['body']['invitation']['body']);
    final qr = protocolMap(i['qr']);
    final before = protocolMap(saved['predecessor']);
    await parseTrustedAddInvitation(
      canonical(offer['body']['invitation']),
      now(),
    );
    await TrustedAddCode.verifyMessage(
      'offer',
      offer,
      before['body']['connector']['sign_key'],
    );
    AddCodeSession.correlate(protocolMap(offer['body']), {
      for (final k in [
        'origin',
        'locator',
        'record_id',
        'record_salt',
        'requester',
      ])
        k: request[k],
      'offer_action_id': request['clientActionId'],
      'ticket_hash': await TrustedAddCode.hash(ticket),
    });
    AddCodeSession.correlate(i, {
      'owner_key': request['owner_key'],
      'epoch': request['epoch'],
      'list_hash': request['list_hash'],
      'admin': false,
    });
    final mailbox = (await store.readSnapshot())['mailbox']['url'] as String;
    if (_mailboxEndpoint(qr['url'] as String) != _mailboxEndpoint(mailbox)) {
      protocolFail('scope_mismatch');
    }
    AddCodeSession.correlate(qr, {
      'binding': store.binding,
      'connector_id': before['body']['connector']['id'],
      'connector_sign': before['body']['connector']['sign_key'],
      'connector_enc': before['body']['connector']['enc_key'],
      'connector_key_id': before['body']['connector']['key_id'],
    });
    AddCodeSession.correlate(ticket, {
      for (final k in ['origin', 'locator', 'record_id', 'record_salt'])
        k: request[k],
      'issued': qr['issued'],
      'expires': qr['expires'],
    });
    // Validate and retain the exact seal once. Re-sealing after this transaction
    // wastes key derivation and makes publication recovery needlessly distinct.
    final record = await TrustedAddCode.sealRecord(saved['code'], ticket);
    await store.transaction((s) async {
      if (s['listHash'] != request['list_hash']) protocolFail('stale_epoch');
      s['addCodeOwner']['offer'] = offer;
      s['addCodeOwner']['ticket'] = ticket;
      s['addCodeOwner']['record'] = record;
      s['addCodeCreation']['issued'] ??= qr['issued'];
      s['addCodeCreation']['expires'] ??= qr['expires'];
    });
    final creation = protocolMap(
      (await store.readSnapshot())['addCodeCreation'],
    );
    _deadline = AddCodeDeadline.recover(
      creation['id'],
      creation['expires'],
      now,
    );
  }

  Future<void> _retryCapacity(Map<String, dynamic> saved) async {
    final status = await _cancelRemote(saved);
    if (status['terminal'] == null) protocolFail('recovery_blocked');
    await verifyAddCodeTerminal(
      store,
      protocolMap(saved['offer']),
      protocolMap(status['terminal']),
    );
    final state = await store.readSnapshot();
    final exhausted =
        state['addCodeCreation']['attempts'] >= 8 ||
        _deadline!.remaining <= Duration.zero;
    await store.transaction((s) async {
      // The explicit capacity refusal proves this record was never published.
      s['addCodeOwner'].remove('recordHash');
    });
    await _cleanup(await _saved());
    if (exhausted || _rejecting) {
      _show(AddCodePhase.cancelled);
      return;
    }
    await _archiveOwner();
    _session = null;
    await start();
  }

  Future<void> _archiveOwner() => store.transaction((s) async {
    final history = List<dynamic>.from(s['addCodeOwnerHistory'] as List? ?? []);
    history.add({'owner': s['addCodeOwner'], 'consent': s['addCode']});
    s['addCodeOwnerHistory'] = history;
    s.remove('addCodeOwner');
    s.remove('addCode');
    s.remove('addCodeTerminal');
  });

  Future<AddCodeSession> _consent(
    Map<String, dynamic> status,
    Map<String, dynamic> saved,
  ) async {
    if (_session != null) return _session!;
    final proof = protocolMap(status['proof']);
    final t = protocolMap(proof['transcript']['transcript']);
    final session = AddCodeSession(
      store: store,
      rejectionJournal: journal,
      sign: (b) => keys.sign(b, owner: true),
      owner: true,
      now: now,
    );
    final record = (await store.readSnapshot())['addCode'];
    if (record == null) {
      await session.begin(
        protocolMap(saved['offer']),
        protocolMap(t['device']),
        [protocolMap(saved['predecessor'])],
      );
    }
    await session.recoverRejection();
    return _session = session;
  }

  @override
  Future<void> check() async {
    if (_closed) return;
    if (_rejecting && !_localRejectionDurable) {
      await reject(mismatch: false);
      return;
    }
    if (_cancelPending) {
      addCodeEvent(
        AddCodeOperation.reconcile,
        'status_coalesced',
        side: 'owner',
        waitingFor: 'cancellation',
      );
      return;
    }
    if (_checking) {
      _refreshPending = true;
      return;
    }
    _checking = true;
    final generation = _offerGeneration;
    try {
      final saved = await _saved();
      if (saved['state'] == 'terminal') {
        await start();
        return;
      }
      if (saved['capacity'] == true) {
        await start();
        return;
      }
      if (saved['offer'] == null) {
        await start();
        return;
      }
      final qr = _qr(saved);
      final live = _deadline!.remaining > Duration.zero;
      final cancelled =
          _cancelAction == saved['request']['request']['clientActionId'];
      final pushes =
          _hasEvidence ||
          port is AddCodeOwnerPushPort &&
              (port as AddCodeOwnerPushPort).ownerPassSupported;
      if (pushes &&
          live &&
          !cancelled &&
          !_catchUpRequired &&
          (_refresh?.idleRead != true || _membership != null)) {
        // The active pass owns progress until it settles or loses transport.
        // An idle read queued behind its proposal can hit the newly sealed
        // candidate's mutation fence and close the commit's mailbox socket.
        addCodeEvent(
          AddCodeOperation.reconcile,
          'status_coalesced',
          side: 'owner',
          waitingFor: 'authenticated_evidence',
        );
        return;
      }
      final admitted = (live || cancelled) && await _takeRead();
      if (!admitted && live) return;
      _catchUpRequired = false;
      if (!live) {
        addCodeEvent(
          AddCodeOperation.reconcile,
          'consent_expired',
          error: const FormatException('pair_expired'),
          side: 'owner',
        );
      }
      // Cancellation has its own quota and returns the signed winning outcome.
      // Exhausted read capacity must never strand an expired published offer.
      final hints = _statusHints;
      final status = admitted
          ? await port.request('trusted_add_status', {
              'clientActionId': hex(randomBytes(16)),
              'pair_id': qr['pair_id'],
              'offer_hash': await TrustedAddCode.hash(saved['offer']),
            })
          : await _cancelRemote(saved);
      if (_offerGeneration != generation) {
        addCodeEvent(
          AddCodeOperation.reconcile,
          'status_superseded',
          side: 'owner',
        );
        return;
      }
      if (await _observeStatus(status, saved)) await start();
      if (_offerGeneration == generation) _observedStatusHints = hints;
      // log-hygiene: ignore addCodeEvent emits the typed error and stable code at this boundary.
    } on Object catch (error) {
      addCodeEvent(AddCodeOperation.reconcile, 'unavailable', error: error);
      if (_offerGeneration == generation && !view.isTerminal) {
        _show(AddCodePhase.unknown);
      }
    } finally {
      _checking = false;
      if (_refreshPending) {
        _refreshPending = false;
        if (_catchUpRequired || _statusHints != _observedStatusHints) {
          _refresh?.notice();
        } else {
          addCodeEvent(
            AddCodeOperation.reconcile,
            'status_coalesced',
            side: 'owner',
            waitingFor: 'peer_transition',
          );
        }
      }
    }
  }

  /// Serialize verified projections, not status reads: cancellation can settle
  /// while an older read is in flight. Its late reply cannot revive this offer
  /// or mutate the next one. Errors propagate to the calling operation's log.
  /// Returns whether publication must resume after releasing the projection queue.
  Future<bool> _observeStatus(
    Map<String, dynamic> status,
    Map<String, dynamic> saved, {
    bool pushed = false,
  }) async {
    final previous = _reconciliation;
    final release = Completer<void>();
    final terminalObserved = _terminalObserved.future;
    _reconciliation = release.future;
    Future<void> Function()? advance;
    try {
      if (previous != null) await previous;
      final current = await _saved();
      if (_closed ||
          current['state'] == 'terminal' ||
          current['request']?['request']?['clientActionId'] !=
              saved['request']['request']['clientActionId']) {
        addCodeEvent(
          AddCodeOperation.reconcile,
          'status_superseded',
          side: 'owner',
        );
        return false;
      }
      final qr = _qr(saved);
      AddCodeSession.correlate(status, {
        'pair_id': qr['pair_id'],
        'offer_hash': await TrustedAddCode.hash(saved['offer']),
      });
      if (status['terminal'] == null &&
          status['receipt'] == null &&
          _deadline!.remaining <= Duration.zero) {
        // Loss of the local witness ends positive consent, not reconciliation.
        // Cancel remotely and verify the winning signed outcome below; neither
        // a restart nor a timeout is evidence that membership did not commit.
        addCodeEvent(
          AddCodeOperation.reconcile,
          'consent_expired',
          error: const FormatException('pair_expired'),
        );
        status = await _cancelRemote(saved);
        AddCodeSession.correlate(status, {
          'pair_id': qr['pair_id'],
          'offer_hash': await TrustedAddCode.hash(saved['offer']),
        });
      }
      if (status['terminal'] != null) {
        await verifyAddCodeTerminal(
          store,
          protocolMap(saved['offer']),
          protocolMap(status['terminal']),
        );
        await settleAddCodeTerminal(
          store,
          keys,
          protocolMap(status['terminal']),
        );
        _offerGeneration++;
        _show(
          AddCodePhase.cancelled,
          endReason: _endReason(status['terminal']),
        );
        await _cleanup(saved);
        return false;
      }
      final verified = (await store.readSnapshot())['addCode'];
      if (verified?['offerHash'] == status['offer_hash']) {
        // An older authenticated delivery cannot revoke evidence already
        // verified for this exact offer. Terminal outcomes were handled above.
        status = {
          ...status,
          'proof': status['proof'] ?? verified['proof'],
          'readiness': status['readiness'] ?? verified['ready'],
          'comparison': status['comparison'] ?? verified['comparison'],
        };
      }
      if (status['proof'] == null) {
        if (!_rejecting &&
            _deadline!.remaining > Duration.zero &&
            saved['state'] != 'offered') {
          return true;
        }
        _show(
          _rejecting || _deadline!.remaining <= Duration.zero
              ? AddCodePhase.unknown
              : AddCodePhase.showingCode,
          code: saved['code'] == null
              ? ''
              : (await TrustedAddCode.parse(saved['code']))['display'],
          waitingFor:
              !_rejecting &&
                  _deadline!.remaining > Duration.zero &&
                  status['state'] == 'joining'
              ? 'pairing_proof'
              : null,
        );
        return false;
      }
      final session = await _consent(status, saved);
      final op = (await store.readSnapshot())['addCode'];
      final rejected = op['fence'] != null;
      final generation = rejected
          ? (op['generation'] as int) - 1
          : op['generation'] as int;
      if (status['receipt'] != null) {
        await _acceptReceipt(status, saved);
        return false;
      }
      if (rejected || _rejecting || _deadline!.remaining <= Duration.zero) {
        _show(AddCodePhase.unknown);
        return false;
      }
      final proof = protocolMap(status['proof']);
      final sas = await session.proof(
        proof,
        generation,
        deviceNonce: proof['transcript']['transcript']['device_nonce'],
      );
      final ready = status['readiness'] ?? op['ready'];
      if (ready == null) return false;
      await session.observeReady(protocolMap(ready), generation);
      final comparison = status['comparison'] ?? op['comparison'];
      if (comparison != null) {
        await session.observeComparison(protocolMap(comparison), generation);
      }
      if (op['approval'] != null) {
        _show(AddCodePhase.waiting, sas: sas);
        // A saved approval is an unknown mutation until its exact bytes have
        // been acknowledged. Never infer connector acceptance from local state.
        final approval = protocolMap(op['approval']);
        if (canonicalString(status['approval']) == canonicalString(approval)) {
          await store.transaction((s) async {
            s['addCode']['approvalAccepted'] = true;
          });
        } else if (op['approvalAccepted'] != true) {
          if (port is AddCodeOwnerPushPort &&
              (port as AddCodeOwnerPushPort).ownerPassSupported) {
            // A cumulative push can predate the tap. Its missing approval
            // cannot acknowledge or retry a later queued mutation. An explicit
            // catch-up can recover the journal-to-outbox crash gap using the
            // same durable request identity.
            if (!pushed) {
              await (port as AddCodeOwnerPushPort).queueApproval(approval);
            }
            addCodeEvent(
              AddCodeOperation.approval,
              'awaiting_acknowledgment',
              side: 'owner',
            );
            return false;
          }
          final acknowledged = await _submitApproval(approval);
          AddCodeSession.correlate(acknowledged, {
            'pair_id': qr['pair_id'],
            'offer_hash': op['offerHash'],
            'approval': approval,
          });
          await store.transaction((s) async {
            s['addCode']['approvalAccepted'] = true;
          });
        }
        if (port is AddCodeOwnerPushPort &&
            (port as AddCodeOwnerPushPort).ownerPassSupported &&
            status['plan_binding'] == null) {
          // Eager preparation publishes the ordinary survivor plan next. Let
          // that drive parallel staging before asking the device manager to
          // assemble its candidate; approval alone is not a prepared plan.
          return false;
        }
        advance = () {
          final action = approval['body']['approval_action_id'] as String;
          if (_membershipAction == action && _membership != null) {
            return _membership!;
          }
          _membershipAction = action;
          return _membership = _advanceMembership(saved, op, generation)
              .whenComplete(() {
                if (_membershipAction != action) return;
                _membership = null;
                final evidence = _membershipEvidence;
                _membershipEvidence = null;
                if (evidence != null && !view.isTerminal) {
                  unawaited(_receiveEvidence(evidence));
                }
              });
        };
      } else {
        _show(
          comparison == null
              ? AddCodePhase.comparingWaiting
              : AddCodePhase.comparing,
          sas: sas,
        );
      }
      return false;
    } finally {
      release.complete();
      if (identical(_reconciliation, release.future)) _reconciliation = null;
      // Network continuation must not hold the projection queue. An already
      // committed receipt can settle while the member runtime reconnects.
      if (advance != null) {
        final continuation = advance().catchError((Object error) {
          // A verified receipt may finish the gesture before reconnect does.
          // Keep a later continuation error observable after that winner.
          addCodeEvent(
            AddCodeOperation.reconcile,
            'membership_unavailable',
            error: error,
            side: 'owner',
          );
          Error.throwWithStackTrace(error, StackTrace.current);
        });
        await Future.any([continuation, terminalObserved]);
      }
    }
  }

  Future<void> _advanceMembership(
    Map<String, dynamic> saved,
    dynamic op,
    int generation,
  ) async {
    final qr = _qr(saved);
    final result = await port.continueMembership(
      qr['pair_id'],
      protocolMap(op['device']),
      () async {
        _deadline!.requireLive();
        final state = await store.readSnapshot();
        requireGroupedAddCodeCreation(store, state);
        final live = state['addCode'];
        if (_rejecting ||
            live['fence'] != null ||
            live['generation'] != generation ||
            live['offerHash'] != op['offerHash'] ||
            live['approval'] == null) {
          protocolFail('pair_used');
        }
      },
    );
    if (result == E2eDeviceChange.applied) {
      if (view.isTerminal || !await _takeRead()) {
        return;
      }
      final current = await _saved();
      if (current['request']?['request']?['clientActionId'] !=
          saved['request']['request']['clientActionId']) {
        return;
      }
      final confirmed = await port.request('trusted_add_status', {
        'clientActionId': hex(randomBytes(16)),
        'pair_id': qr['pair_id'],
        'offer_hash': op['offerHash'],
      });
      if (confirmed['receipt'] != null) {
        await _observeStatus(confirmed, saved);
      }
    }
  }

  Future<void> _acceptReceipt(
    Map<String, dynamic> status,
    Map<String, dynamic> saved,
  ) async {
    final op = (await store.readSnapshot())['addCode'];
    final rejected = op['fence'] != null;
    await _session!.acceptCommitted(
      status,
      rejected ? (op['generation'] as int) - 1 : op['generation'],
      historicalRejected: rejected,
    );
    // The commit response may have been lost before reconnect advanced A's
    // pins and keys. The verified receipt is sufficient to finish that local
    // transition, while a later already-pinned epoch must remain authoritative.
    await store.transaction((s) async {
      if (s['list']['body']['epoch'] < status['list']['body']['epoch']) {
        await pinDeviceList(s, protocolMap(status['list']), s['owner']);
      }
    });
    await keys.activatePinned(store);
    final planId = status['receipt']['body']['plan_id'] as String;
    await keys.retireAddCodeEvidence(planId);
    await store.transaction((s) async {
      if (s['deviceChange']?['planId'] == planId) s.remove('deviceChange');
      if (s['normalProposal'] == planId) s.remove('normalProposal');
      if (s['addCodeSurvivors']?[planId] != null) {
        s['addCodeSurvivors'][planId]['state'] = 'committed';
      }
      if (s['listHash'] == status['receipt']['body']['list_hash']) {
        s['membershipConfirmed'] = s['listHash'];
      }
    });
    _offerGeneration++;
    _show(
      rejected ? AddCodePhase.addedBeforeCancel : AddCodePhase.added,
      device: op['device']['id'],
    );
    await _cleanup(saved);
  }

  @override
  Future<void> match() async {
    if (_closed || view.phase != AddCodePhase.comparing) {
      addCodeEvent(AddCodeOperation.approval, 'blocked', side: 'owner');
      return;
    }
    try {
      _deadline!.requireLive();
      if (_rejecting || view.phase != AddCodePhase.comparing) {
        protocolFail('pair_used');
      }
      final op = (await store.readSnapshot())['addCode'];
      final approval = await _session!.approve(op['generation']);
      await store.transaction((s) async {
        // Share one durable action with negotiated eager preparation. The
        // legacy continuation reuses it too, so reconnect never creates a
        // competing prepare intent after an uncertain approval response.
        final change = s['deviceChange'];
        final pair = _qr(protocolMap(s['addCodeOwner']))['pair_id'];
        if (change != null && change['pairId'] != pair) {
          protocolFail('work_busy');
        }
        s['deviceChange'] ??= {
          'endpoint': null,
          'pairId': pair,
          'actionId': approval['body']['approval_action_id'],
          'epoch': s['list']['body']['epoch'],
          'previous': s['listHash'],
          'remove': <String>[],
        };
      });
      _show(AddCodePhase.waiting);
      _refresh?.expectPeer(fallback: const Duration(seconds: 5));
      final saved = await _saved();
      if (port is AddCodeOwnerPushPort &&
          (port as AddCodeOwnerPushPort).ownerPassSupported) {
        // Local queueing is still an unknown mutation. Authenticated progress
        // acknowledges approval and drives membership through _observeStatus.
        await (port as AddCodeOwnerPushPort).queueApproval(approval);
        return;
      }
      final status = await _submitApproval(approval);
      await _observeStatus(status, saved);
      // log-hygiene: ignore addCodeEvent emits the typed error and stable code at this boundary.
    } on Object catch (error) {
      addCodeEvent(AddCodeOperation.approval, 'unavailable', error: error);
      if (!view.isTerminal) _show(AddCodePhase.unknown);
    }
  }

  @override
  Future<void> reject({required bool mismatch}) =>
      _rejection ??= _reject(mismatch: mismatch);

  Future<void> _reject({required bool mismatch}) async {
    _rejecting = true;
    _offerGeneration++;
    final operation = nextAddCodeOperationId();
    final watch = Stopwatch()..start();
    addCodeEvent(
      AddCodeOperation.rejection,
      'started',
      side: 'owner',
      operationId: operation,
    );
    try {
      final saved = await _saved();
      if (_session != null) {
        final op = (await store.readSnapshot())['addCode'];
        await _session!.reject(op['generation'], mismatch: mismatch);
      }
      // Pre-proof cancellation is durable even before a consent session exists.
      await journal.transaction((s) async {
        s['ownerRejection'] = {
          'action': saved['request']['request']['clientActionId'],
          'reason': mismatch ? 'sas_mismatch' : 'user_cancelled',
        };
      });
      await store.transaction((s) async {
        s['addCodeOwner']['rejection'] = mismatch
            ? 'sas_mismatch'
            : 'user_cancelled';
        for (final field in ['code', 'ticket', 'record']) {
          s['addCodeOwner'].remove(field);
        }
      });
      if (saved['state'] == 'terminal' &&
          (await store.readSnapshot())['addCode']?['result'] != null) {
        final op = (await store.readSnapshot())['addCode'];
        _show(AddCodePhase.addedBeforeCancel, device: op['device']['id']);
        return;
      }
      _localRejectionDurable = true;
      _show(AddCodePhase.unknown, code: '', sas: '');
      addCodeEvent(
        AddCodeOperation.rejection,
        'local_rejection_durable',
        side: 'owner',
        operationId: operation,
        elapsed: watch.elapsed,
      );
      final current = await _saved();
      final status = await _cancelRemote(current);
      await _observeStatus(status, current);
      addCodeEvent(
        AddCodeOperation.rejection,
        'ok',
        side: 'owner',
        operationId: operation,
        elapsed: watch.elapsed,
      );
      // log-hygiene: ignore addCodeEvent emits the typed error and stable code at this boundary.
    } on Object catch (error) {
      if (!_localRejectionDurable) _rejection = null;
      addCodeEvent(
        AddCodeOperation.rejection,
        'unavailable',
        error: error,
        side: 'owner',
        operationId: operation,
        elapsed: watch.elapsed,
      );
      _show(AddCodePhase.unknown);
    }
  }

  Future<void> _cleanup(Map<String, dynamic> saved) async {
    _refresh?.close();
    await _delivery?.cancel();
    await _evidence?.cancel();
    await _reconnections?.cancel();
    _refresh = null;
    _refreshPair = null;
    _displayTimer?.cancel();
    await _witnessLoss?.cancel();
    _witnessLoss = null;
    _displayTimer = null;
    // Commit the verified outcome before best-effort rendezvous deletion; a
    // lost cleanup response cannot turn a proven commit back into unknown.
    await store.transaction((s) async {
      s['addCodeOwner']['qr'] = {..._qr(saved)}..remove('secret');
      s['addCodeOwner']['state'] = 'terminal';
      s['addCodeOwner']['cleanupPending'] = true;
      s['addCodeOwner'].remove('code');
      s['addCodeOwner'].remove('ticket');
      s['addCodeOwner'].remove('record');
      s['addCodeOwner'].remove('offer');
      s['addCode']?.remove('offer');
      _settleGroupedSibling(s);
    });
    try {
      if (saved['recordHash'] != null) {
        final ack = await port.frame({
          'type': 'add_code_delete',
          'locator': saved['request']['request']['locator'],
          'record_hash': saved['recordHash'],
        });
        exact(ack, ['type', 'locator', 'record_hash']);
        AddCodeSession.correlate(ack, {
          'type': 'add_code_deleted',
          'locator': saved['request']['request']['locator'],
          'record_hash': saved['recordHash'],
        });
      }
      await store.transaction((s) async {
        s['addCodeOwner']['cleanupPending'] = false;
      });
      // log-hygiene: ignore addCodeEvent emits the typed error and stable code at this boundary.
    } on Object catch (error) {
      addCodeEvent(
        AddCodeOperation.reconcile,
        'cleanup_unavailable',
        error: error,
      );
      _arm();
    }
    // The projection is immediate, but an action must not return before its
    // durable terminal state and cleanup outcome are recorded.
    if (!_terminalObserved.isCompleted) _terminalObserved.complete();
  }

  @override
  Future<void> submit(String input) async =>
      protocolFail('unsupported_operation');
  @override
  Future<void> newCode() async {
    await _reconciliation;
    final saved = await _saved();
    if (saved['state'] != 'terminal') protocolFail('work_busy');
    if (saved['cleanupPending'] == true) {
      await _cleanup(saved);
      if ((await _saved())['cleanupPending'] == true) protocolFail('work_busy');
    }
    _offerGeneration++;
    await _archiveOwner();
    await store.transaction((s) async {
      s.remove('addCodeCreation');
    });
    _session = null;
    _terminalObserved = Completer<void>();
    _deadline = null;
    _stageStarted = _sessionStarted = null;
    _rejecting = false;
    _localRejectionDurable = false;
    _rejection = null;
    _cancelRequest = null;
    view = const AddCodeView(AddCodePhase.creating);
    await start();
  }

  @override
  Future<void> presented() async {}
  @override
  Future<void> close() async {
    _closed = true;
    _refresh?.close();
    await _delivery?.cancel();
    await _evidence?.cancel();
    await _reconnections?.cancel();
    _displayTimer?.cancel();
    await _witnessLoss?.cancel();
  }
}

/// Noncommit requires a signed terminal receipt; transport absence is unknown.
Future<void> verifyAddCodeTerminal(
  SecureProtocolStore store,
  Map<String, dynamic> offer,
  Map<String, dynamic> terminal, {
  String? archivedOfferHash,
}) async {
  final i = protocolMap(offer['body']['invitation']['body']);
  await TrustedAddCode.verifyMessage(
    'terminal-receipt',
    terminal,
    i['qr']['connector_sign'],
  );
  final snapshot = await store.readSnapshot();
  final op = archivedOfferHash == null
      ? snapshot['addCode']
      : snapshot['addCodeHistory']?[archivedOfferHash];
  AddCodeSession.correlate(protocolMap(terminal['body']), {
    'binding': i['qr']['binding'],
    'pair_id': i['qr']['pair_id'],
    'offer_hash': await TrustedAddCode.hash(offer),
    'invitation_hash': await TrustedAddCode.hash(offer['body']['invitation']),
    'predecessor_epoch': i['epoch'],
    'predecessor_hash': i['list_hash'],
    if (op?['transcript'] != null)
      'transcript_hash': await TrustedAddCode.hash(op['transcript']),
  });
  await store.transaction((s) async {
    final operation = archivedOfferHash == null
        ? s['addCode']
        : s['addCodeHistory']?[archivedOfferHash];
    if (operation?['result'] != null) protocolFail('revision_conflict');
    if (archivedOfferHash == null) {
      s['addCodeTerminal'] = terminal;
    } else {
      s['addCodeHistory'] ??= <String, dynamic>{};
      s['addCodeHistory'][archivedOfferHash] = {
        ...?operation as Map<String, dynamic>?,
        'terminal': terminal,
      };
    }
  });
}
