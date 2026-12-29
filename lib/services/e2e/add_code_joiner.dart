// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../features/e2e/application/add_code_controller.dart';
import '../hermes/hermes_e2e_mailbox.dart';
import 'add_code_budget.dart';
import 'add_code_refresh.dart';
import 'add_code_deadline.dart';
import 'add_code_diagnostics.dart';
import 'add_code_owner.dart' show verifyAddCodeTerminal;
import 'add_code_relay.dart';
import 'add_code_session.dart';
import 'add_code_wire.dart';
import 'protocol/protocol.dart';
import 'protocol/trusted_add_code.dart';
import 'protocol/trusted_add_auto_discovery.dart';
import 'trusted_add_auto_diagnostics.dart';

part 'add_code_joiner_rejection.dart';
part 'add_code_joiner_receipts.dart';
part 'add_code_joiner_lifecycle.dart';

/// B's ticket and fresh keys live outside the installed-agent registry. Only
/// the receipt transaction may pin a real binding or expose an agent.
final class AddCodeJoiner implements AddCodeActions {
  AddCodeJoiner({
    required this.local,
    required this.storeFor,
    required this.keysFor,
    required this.journalFor,
    required this.relay,
    required this.connect,
    required this.install,
    required this.removeRevokedBinding,
    int Function()? now,
    this.monotonicNow,
    this.automatic = true,
  }) : now = now ?? (() => DateTime.now().millisecondsSinceEpoch);
  final SecureProtocolStore local;
  final SecureProtocolStore Function(String) storeFor, journalFor;
  final BindingKeys Function(String) keysFor;
  final AddCodeRelay relay;
  final Future<HermesMailboxSession> Function(Map<String, dynamic>, BindingKeys)
  connect;
  final Future<void> Function(SecureProtocolStore, BindingKeys, String) install;
  final Future<void> Function(String) removeRevokedBinding;
  final int Function() now;
  final int Function()? monotonicNow;
  final bool automatic;
  @override
  void Function() onChanged = () {};
  @override
  AddCodeView view = const AddCodeView(AddCodePhase.entering);
  AddCodeDeadline? _deadline;
  SecureProtocolStore? _store;
  BindingKeys? _keys;
  AddCodeSession? _session;
  AddCodeWire? _wire;
  HermesMailboxSession? _mailbox;
  HermesMailboxSession? _noticeMailbox;
  Future<void>? _noticeReader;
  Map<String, dynamic>? _pushedStatus;
  bool _socketStatusKnown = false;
  bool _comparisonAcknowledged = false;
  AddCodeRefresh? _refresh;
  StreamSubscription<void>? _delivery;
  StreamSubscription<AddCodeDeadline>? _witnessLoss;
  Timer? _witnessTimer;
  String? _refreshPair;
  int _statusHints = 0;
  int _observedStatusHints = 0;
  String? _statusRequestId;
  int _statusRequestHints = 0;
  int _statusAttemptHints = 0;
  bool _refreshPending = false;
  bool _closed = false, _rejected = false;
  bool _bootstrapRetired = false, _historyPending = false;
  Completer<void>? _workDone;
  bool get _working => _workDone != null;
  void _finishWork() {
    final done = _workDone;
    _workDone = null;
    done?.complete();
    if (_refreshPending) {
      _refreshPending = false;
      if (_statusHints != _statusAttemptHints) {
        _refresh?.notice();
      } else {
        addCodeEvent(
          AddCodeOperation.reconcile,
          'status_coalesced',
          side: 'joiner',
          waitingFor: 'peer_transition',
        );
      }
    }
  }

  bool _rejectionDurable = false;
  int? _stageStarted, _sessionStarted;

  void _show(
    AddCodePhase phase, {
    String? sas,
    bool? terminal,
    AddCodeEndReason? endReason,
  }) {
    if (_closed) return;
    if (phase == AddCodePhase.added) {
      _refresh?.close();
      _refresh = null;
    }
    final timestamp = now();
    _sessionStarted ??= timestamp;
    _stageStarted ??= timestamp;
    final stageElapsed = Duration(milliseconds: timestamp - _stageStarted!);
    if (view.phase != phase) _stageStarted = timestamp;
    view = AddCodeView(
      phase,
      sas: sas ?? view.sas,
      remaining: _deadline?.remaining ?? Duration.zero,
      endReason: endReason,
      terminal: terminal,
    );
    addCodeEvent(
      AddCodeOperation.reconcile,
      phase.name,
      error: view.outcome == AddCodeOutcome.timedOut
          ? TimeoutException('add_code_consent_expired')
          : null,
      side: 'joiner',
      outcome: view.outcome.name,
      waitingFor: switch (phase) {
        AddCodePhase.showingCode => 'redemption',
        AddCodePhase.checking => 'ticket',
        AddCodePhase.comparingWaiting => 'joiner_comparison',
        AddCodePhase.comparing => 'local_comparison',
        AddCodePhase.waiting || AddCodePhase.unknown =>
          view.sas.isEmpty
              ? 'ticket_or_comparison'
              : 'owner_approval_or_receipt',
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
        side: 'joiner',
        outcome: view.outcome.name,
      );
    }
    onChanged();
  }

  // The frozen revision-6 Pair route stores 16 packets. Every chain page costs
  // a request and a result, and hello, challenge, proof, readiness and
  // comparison need five more. A sixth page can never leave room to confirm.
  static const _chainPageLimit = 5;

  void _showHistoryTooLong() => _show(
    AddCodePhase.unavailable,
    terminal: true,
    endReason: AddCodeEndReason.historyTooLong,
  );

  // Only B's own page count raises this code; a generic `limit_exceeded`
  // never becomes this outcome. B's own rejection still takes priority.
  void _unresolved({Object? error, String? sas}) =>
      error is FormatException &&
          error.message == 'pair_history_too_long' &&
          !_rejected
      ? _showHistoryTooLong()
      : _showUnresolved(error: error, sas: sas);

  void _showUnresolved({Object? error, String? sas}) => _show(
    view.phase == AddCodePhase.added
        ? AddCodePhase.added
        : _rejected && _rejectionDurable
        ? AddCodePhase.rejected
        : error is FormatException &&
              {'pair_used', 'forbidden'}.contains(error.message)
        ? AddCodePhase.unavailable
        : _deadline?.expired == true
        ? AddCodePhase.unconfirmed
        : view.phase == AddCodePhase.comparing &&
              (_deadline?.remaining ?? Duration.zero) > Duration.zero
        ? AddCodePhase.comparing
        : AddCodePhase.waiting,
    sas: sas,
  );

  Future<Map<String, dynamic>?> _pending() async =>
      (await local.readRecord()).snapshot?['joining'] as Map<String, dynamic>?;
  Future<void> _save(String field, Object? value) =>
      local.transaction((s) async {
        s['joining'][field] = value;
      });
  void _arm() {
    if (!automatic || _closed) return;
    if (_bootstrapRetired ||
        (view.phase == AddCodePhase.entering ||
                view.endReason == AddCodeEndReason.historyTooLong) &&
            !_historyPending) {
      _refresh?.close();
      _refresh = null;
      return;
    }
    _witnessLoss ??= AddCodeDeadline.losses.listen((deadline) {
      if (!identical(_deadline, deadline) || _closed || view.isTerminal) return;
      _statusHints++;
      addCodeEvent(
        AddCodeOperation.reconcile,
        'consent_refresh',
        side: 'joiner',
      );
      _refresh?.notice();
    });
    _witnessTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (!_closed && !view.isTerminal) _deadline?.checkWitness();
    });
    _refresh ??= AddCodeRefresh(refresh: check, side: 'joiner')..start();
  }

  void _watchPair(String binding, String pair, String recipient) {
    if (!automatic || _refreshPair == pair) return;
    _refreshPair = pair;
    unawaited(_delivery?.cancel());
    _delivery = AddCodeDelivery.watch(binding, pair, recipient: recipient)
        .listen((_) {
          _statusHints++;
          addCodeEvent(
            AddCodeOperation.reconcile,
            'delivery_refresh',
            side: 'joiner',
          );
          _arm();
          _refresh?.notice();
        });
  }

  Future<bool> _takeRead({int reserve = 0}) => local.transaction(
    (s) async => takeAddCodeStatusRead(
      protocolMap(s['joining']),
      'joiner',
      idle: _refresh?.idleRead == true,
      reserve: reserve,
    ),
  );

  @override
  Future<void> start() async {
    if (_closed) return;
    if (_working) {
      _refreshPending = true;
      return;
    }
    _workDone = Completer<void>();
    try {
      await AddCodeBudget(store: local, now: now).recoverOrphan();
      await _reconcileArchived();
      final pending = await _pending();
      if (pending == null) {
        _show(AddCodePhase.entering);
        _arm();
        return;
      }
      if (pending['archiving'] == true) {
        await _replaceCode();
        return;
      }
      _rejected = pending['rejection'] != null;
      _rejectionDurable = _rejected;
      await _resume(pending);
      _arm();
      // log-hygiene: ignore addCodeEvent emits the typed error and stable code at this boundary.
    } on Object catch (error) {
      addCodeEvent(AddCodeOperation.reconcile, 'unavailable', error: error);
      _unresolved(error: error);
      _arm();
    } finally {
      _finishWork();
    }
  }

  @override
  Future<void> submit(String input) async {
    if (_working || _closed) return;
    _workDone = Completer<void>();
    AddCodeSubmission? submission;
    final budget = AddCodeBudget(store: local, now: now);
    try {
      // Syntax/checksum failures cannot reach the relay or consume a KDF slot.
      final parsed = await TrustedAddCode.parse(input);
      final codeHash = await TrustedAddCode.hash(parsed['canonical']);
      void requireLegacy(Map<String, dynamic> state) {
        if (!TrustedAddAutoDiscovery.selected(state, codeHash)) return;
        final trace = AddAutoTrace(
          AddAutoOperation.discover,
          AddAutoSide.joiner,
        );
        trace.discovery('selected', 'upgrade_required');
        protocolFail('upgrade_required');
      }

      requireLegacy((await local.readRecord()).snapshot ?? {});
      if (await _pending() != null) protocolFail('work_busy');
      await budget.recoverOrphan();
      submission = await budget.submit(input);
      _show(AddCodePhase.checking);
      final records = await relay.fetch(input);
      if (_rejected) protocolFail('pair_used');
      final ticket = await openAddCodeRecords(
        input,
        records,
        relay.origin.origin,
        now(),
      );
      if (_rejected) protocolFail('pair_used');
      final keyBinding = 'gw-adc-${hex(randomBytes(16))}';
      final keys = keysFor(keyBinding);
      final device = await keys.create();
      final header = <String, dynamic>{
        'extension': 'trusted_add_code_v1',
        'revision': 6,
        'origin': relay.origin.origin,
        'ticket_id': ticket['ticket_id'],
        'request_id': hex(randomBytes(16)),
      };
      final hash = await TrustedAddCode.hash(ticket);
      final body = <String, dynamic>{
        ...header,
        'ticket_hash': hash,
        'device': device,
        'issued': ticket['issued'],
        'expires': ticket['expires'],
      };
      final proof = await TrustedAddCode.ticketRequestProof(
        ticket['ticket_key'],
        body,
      );
      final signed = {
        'body': body,
        'proof': proof,
        'signature': hex(
          (await keys.sign(
            TrustedAddCode.signaturePayload(
              'ticket-redeem-signature',
              body,
              proof: proof,
            ),
          )).bytes,
        ),
      };
      final context = TrustedAddCode.ticketHpkeContext('request', hash, header);
      final sealed = await hpkeSeal(
        unhex(ticket['bootstrap_enc']),
        context['info']!,
        context['aad']!,
        padAddCode(signed, 4096),
      );
      final packet = {
        'header': header,
        'enc': hex(sealed.enc),
        'ciphertext': hex(sealed.ct),
      };
      await local.transaction((s) async {
        if (s['joining'] != null) protocolFail('work_busy');
        requireLegacy(s);
        s['joining'] = {
          'keyBinding': keyBinding,
          'statusReads': 0,
          'ticketReads': 0,
          'ticket': ticket,
          'packet': packet,
          'device': device,
          'submission': submission!.id,
          'locator': submission.locator,
          'rejection': _rejected ? 'user_cancelled' : null,
        };
      });
      _deadline = AddCodeDeadline.create(
        hash,
        ticket['issued'],
        ticket['expires'],
        now,
        monotonicNow: monotonicNow,
      );
      await _resume((await _pending())!);
      _arm();
      // log-hygiene: ignore addCodeEvent emits the typed error and stable code at this boundary.
    } on Object catch (error) {
      addCodeEvent(AddCodeOperation.ticket, 'unavailable', error: error);
      if (await _pending() == null) {
        if (submission != null) {
          await budget.finish(
            submission,
            AddCodeSubmissionOutcome.unsuccessful,
          );
        }
        _show(
          error is FormatException &&
                  {'invalid_code', 'bad_checksum'}.contains(error.message)
              ? AddCodePhase.invalidInput
              : AddCodePhase.unavailable,
          terminal: true,
        );
      } else {
        _unresolved(error: error);
        _arm();
      }
    } finally {
      _finishWork();
    }
  }

  Future<Map<String, dynamic>?> _ticketOffer(
    Map<String, dynamic> pending, {
    int? archiveIndex,
  }) async {
    if (pending['offer'] != null) return protocolMap(pending['offer']);
    final ticket = protocolMap(pending['ticket']);
    if (now() >= ticket['expires']) protocolFail('pair_expired');
    _arm();
    _refresh?.expectTicket();
    final admitted = await local.transaction(
      (s) async => takeAddCodeTicketRead(
        protocolMap(
          archiveIndex == null
              ? s['joining']
              : s['rejectedJoins'][archiveIndex],
        ),
      ),
    );
    if (!admitted) return null;
    final response = await relay.ticket(protocolMap(pending['packet']));
    if (response['pending'] == true) {
      addCodeEvent(
        AddCodeOperation.ticket,
        'pending',
        waitingFor: 'ticket_result',
      );
      return null;
    }
    final keys = keysFor(pending['keyBinding']);
    final packet = protocolMap(response['packet']);
    final header = protocolMap(pending['packet']['header']);
    final hash = await TrustedAddCode.hash(ticket);
    final ctx = TrustedAddCode.ticketHpkeContext('result', hash, header);
    final result = unpadAddCode(
      await hpkeOpen(
        await keys.recipient(),
        unhex(packet['enc']),
        ctx['info']!,
        ctx['aad']!,
        unhex(packet['ciphertext']),
      ),
      32768,
    );
    exact(result, ['body', 'mac']);
    requireHex(result['mac'], 32);
    if (!constantTimeEqual(
      unhex(result['mac']),
      unhex(
        await TrustedAddCode.ticketResultMac(
          ticket['ticket_key'],
          protocolMap(result['body']),
        ),
      ),
    )) {
      protocolFail('invalid_proof');
    }
    AddCodeSession.correlate(protocolMap(result['body']), {
      'request_id': header['request_id'],
      'ticket_hash': hash,
      'device': pending['device'],
    });
    final offer = protocolMap(result['body']['offer']);
    final qr = protocolMap(offer['body']['invitation']['body']['qr']);
    await parseTrustedAddInvitation(
      canonical(offer['body']['invitation']),
      now(),
    );
    await TrustedAddCode.verifyMessage('offer', offer, qr['connector_sign']);
    AddCodeSession.correlate(protocolMap(offer['body']), {
      for (final k in ['origin', 'locator', 'record_id', 'record_salt'])
        k: ticket[k],
      'ticket_hash': hash,
    });
    AddCodeSession.correlate(qr, {
      'issued': ticket['issued'],
      'expires': ticket['expires'],
    });
    if (Uri.parse(qr['url']).replace(scheme: 'https').origin !=
        relay.origin.origin) {
      protocolFail('scope_mismatch');
    }
    await local.transaction((s) async {
      final saved = archiveIndex == null
          ? s['joining']
          : s['rejectedJoins'][archiveIndex];
      saved['offer'] = offer;
      saved['offerHash'] = await TrustedAddCode.hash(offer);
    });
    _refresh?.ticketComplete();
    return offer;
  }

  Future<void> _resume(Map<String, dynamic> pending) async {
    if (pending['terminal'] != true && _bootstrapUnavailable(pending)) {
      await _retireBootstrap(pending);
      _show(AddCodePhase.rejected, terminal: false);
      return;
    }
    if (pending['terminal'] == true) {
      if (pending['abortOnly'] == true) {
        _show(AddCodePhase.rejected, terminal: true);
        return;
      }
      final state = storeFor(pending['binding']);
      final record = await state.readRecord();
      if (record.state == ProtocolRecordState.retired) {
        // Removal is a durable local decision. This completed operation has
        // nothing left to reconcile and must not reopen its erased binding.
        await _replaceCode();
        return;
      }
      final snapshot = await state.readSnapshot(), op = snapshot['addCode'];
      if (pending['rejection'] == null && op?['state'] == 'paired') {
        await state.requireAddCodeAdmission(snapshot);
        _show(AddCodePhase.added);
      } else {
        _show(
          pending['rejection'] != null
              ? AddCodePhase.rejected
              : AddCodePhase.unavailable,
          terminal: true,
        );
      }
      return;
    }
    if (pending['abortTerminal'] == true) {
      await _finishRejectedTicket(pending);
      return;
    }
    _keys ??= keysFor(pending['keyBinding']);
    final ticket = pending['ticket'] as Map<String, dynamic>?;
    if (pending['offer'] == null) {
      _deadline ??= AddCodeDeadline.recover(
        await TrustedAddCode.hash(ticket),
        ticket!['expires'],
        now,
      );
      final offer = await _ticketOffer(pending);
      if (offer == null) {
        _unresolved();
        return;
      }
      pending = (await _pending())!;
    }
    if (pending['rejection'] != null &&
        (pending['stateBinding'] == null || pending['abortOnly'] == true)) {
      await _reconcileRejectedTicket(pending);
      return;
    }
    if (pending['historyTooLong'] == true && !_rejected) {
      // Same deterministic outcome; do not spend the route on the pages again.
      _showHistoryTooLong();
      return;
    }
    final offer = protocolMap(pending['offer']);
    final qr = protocolMap(offer['body']['invitation']['body']['qr']);
    _watchPair(qr['binding'], qr['pair_id'], pending['device']['id']);
    // A failed replacement may already have fenced its previous handle.
    // Until consent begins, reacquire the current binding generation on retry.
    if (_session == null) _store = storeFor(qr['binding']);
    await _prepareBinding(pending, offer, qr);
    _session ??= AddCodeSession(
      store: _store!,
      sign: (message) async {
        _requireConsent();
        final signature = await _keys!.sign(message);
        _requireConsent();
        return signature;
      },
      rejectionJournal: journalFor(qr['binding']),
      owner: false,
      now: now,
    );
    final offerHash = await TrustedAddCode.hash(offer);
    _deadline ??= AddCodeDeadline.recover(offerHash, qr['expires'], now);
    _wire ??= AddCodeWire(
      store: _store!,
      keys: _keys!,
      offer: offer,
      device: protocolMap(pending['device']),
    );
    // A global joining journal fences even a rejection before begin/chain.
    _rejected = _rejected || pending['rejection'] != null;
    _rejectionDurable = _rejectionDurable || pending['rejection'] != null;
    await _session!.recoverRejection();
    var record = await _store!.readRecord();
    if (_rejected &&
        record.snapshot?['addCode']?['fence'] == null &&
        record.snapshot?['addCode'] != null) {
      await _session!.reject(
        record.snapshot!['addCode']['generation'],
        mismatch: pending['rejection'] == 'sas_mismatch',
      );
      record = await _store!.readRecord();
    }
    if (record.snapshot?['addCode']?['fence'] != null) {
      _rejected = true;
      _rejectionDurable = true;
    }
    if (record.snapshot?['addCode']?['state'] == 'paired' && !_rejected) {
      await _install(pending, qr);
      return;
    }
    if (!_rejected &&
        _deadline!.remaining <= Duration.zero &&
        _deadline!.witnessLost) {
      addCodeEvent(
        AddCodeOperation.reconcile,
        'consent_unavailable',
        error: const FormatException('recovery_blocked'),
        side: 'joiner',
        remaining: _deadline!.remaining,
      );
      final op = record.snapshot?['addCode'] as Map<String, dynamic>?;
      if (op?['localConsent'] == null) {
        await reject(mismatch: false);
      } else {
        await _tryAbort(
          pending,
          op,
          mismatch: false,
          waitingFor: 'consent_lost',
        );
        _show(AddCodePhase.waiting);
        await _status(pending, qr);
      }
      return;
    }
    if (_rejected || _deadline!.remaining <= Duration.zero) {
      final op = record.snapshot?['addCode'];
      String? sas;
      if (op?['transcript'] != null) {
        sas = (await TrustedAddCode.pairValues(
          protocolMap(op['transcript']),
          qr['secret'],
        ))['sas'];
      }
      _unresolved(sas: sas);
      if (_rejected) {
        await _tryAbort(
          pending,
          op,
          mismatch: pending['rejection'] == 'sas_mismatch',
          waitingFor: 'durable_rejection',
        );
      }
      await _status(pending, qr);
      return;
    }
    try {
      if (automatic &&
          _mailbox == null &&
          record.snapshot?['addCode']?['proof'] != null) {
        final receiver = await connect(qr, _keys!);
        if (_closed || _rejected || _deadline!.remaining <= Duration.zero) {
          await receiver.close();
          return;
        }
        _mailbox = receiver;
        addCodeEvent(
          AddCodeOperation.open,
          'receipt_receiver_reconnected',
          side: 'joiner',
        );
      }
      if (record.snapshot?['addCode'] == null) {
        final chain = await _chain(pending, offer, qr);
        await _session!.begin(offer, protocolMap(pending['device']), chain);
      }
      record = await _store!.readRecord();
      var op = protocolMap(record.snapshot!['addCode']);
      final generation = op['generation'] as int;
      if (op['proof'] == null) {
        final nonce = op['deviceNonce'] as String? ?? hex(randomBytes(32));
        await _store!.transaction((s) async {
          s['addCode']['deviceNonce'] = nonce;
        });
        await _send('hello', {
          'pair_id': qr['pair_id'],
          'offer_hash': offerHash,
          'invitation_hash': await TrustedAddCode.hash(
            offer['body']['invitation'],
          ),
          'sas_commitment': offer['body']['sas_commitment'],
          'device': pending['device'],
          'device_nonce': nonce,
        }, qr);
        final challenge = await _next('challenge');
        exact(challenge, [
          'transcript',
          'connector_proof',
          'connector_signature',
        ]);
        final t = protocolMap(challenge['transcript']);
        await TrustedAddCode.verifyTranscript(
          offer,
          t,
          protocolMap(pending['device']),
          nonce,
          now(),
        );
        final values = await TrustedAddCode.pairValues(t, qr['secret']);
        await _requirePositive(generation);
        final proof = <String, dynamic>{
          ...challenge,
          'device_proof': values['device_proof'],
          'device_signature': hex(
            (await _keys!.sign(
              TrustedAddCode.signaturePayload('pair-transcript', t),
            )).bytes,
          ),
        };
        await _requirePositive(generation);
        await _session!.proof(proof, generation, deviceNonce: nonce);
        await _send('proof', proof, qr);
      }
      op = (await _store!.readSnapshot())['addCode'];
      final values = await TrustedAddCode.pairValues(
        protocolMap(op['transcript']),
        qr['secret'],
      );
      await _requirePositive(generation);
      _show(
        op['localConsent'] == null
            ? AddCodePhase.comparing
            : AddCodePhase.waiting,
        sas: values['sas'],
      );
      if (op['localConsent'] != null && !_comparisonAcknowledged) {
        await _send('comparison', protocolMap(op['comparison']), qr);
      }
      _listenForStatus();
      await _status(pending, qr);
    } finally {
      await _recoverConsent();
    }
  }

  // A deadline is evidence at use time, never a permit spanning an await.
  void _requireConsent() {
    if (_closed || _rejected) protocolFail('pair_used');
    _deadline!.requireLive();
  }

  Future<int?> _requirePositive([int? generation]) async {
    _requireConsent();
    await _session?.recoverRejection();
    final op = (await _store!.readRecord()).snapshot?['addCode'];
    _requireConsent();
    if (op?['fence'] != null ||
        generation != null && op?['generation'] != generation) {
      protocolFail('pair_used');
    }
    return op?['generation'] as int?;
  }

  Future<void> _recoverConsent() async {
    if (_closed || _rejected || view.isTerminal) return;
    if (_deadline!.remaining > Duration.zero) return;
    final pending = await _pending();
    if (pending != null) await _resume(pending);
  }

  Future<void> _prepareBinding(
    Map<String, dynamic> pending,
    Map<String, dynamic> offer,
    Map<String, dynamic> qr,
  ) async {
    var existing = await _store!.readRecord();
    final hash = await TrustedAddCode.hash(offer);
    final snapshot = existing.snapshot;
    if (snapshot?['addCode']?['offerHash'] == hash) {
      AddCodeSession.correlate(protocolMap(snapshot!['addCode']), {
        'device': pending['device'],
      });
      return;
    }
    if (snapshot?['mode'] != null) {
      // A fresh ticket alone cannot overwrite an installed endpoint. Fetch the
      // chain using provisional state, so no old pins, packets or fences change
      // until the same owner's signed extension proves that endpoint revoked.
      final wire = AddCodeWire(
        store: storeFor(pending['keyBinding']),
        keys: _keys!,
        offer: offer,
        device: protocolMap(pending['device']),
      );
      _deadline ??= AddCodeDeadline.recover(hash, qr['expires'], now);
      _wire = wire;
      await _save('stateBinding', pending['keyBinding']);
      final chain = await _chain(pending, offer, qr);
      final pinned = snapshot!['list'];
      final epoch = pinned['body']['epoch'] as int;
      final oldDevice = (await keysFor(qr['binding']).publicDevice())['id'];
      if (snapshot['owner'] !=
              offer['body']['invitation']['body']['owner_key'] ||
          epoch > chain.length ||
          await TrustedAddCode.hash(chain[epoch - 1]) != snapshot['listHash'] ||
          (chain.last['body']['devices'] as List).any(
            (d) => d['id'] == oldDevice,
          ) ||
          snapshot['addCode']?['owner'] != false ||
          snapshot['addCode']?['state'] != 'paired') {
        addCodeEvent(
          AddCodeOperation.reconcile,
          'binding_in_use',
          error: const FormatException('pair_used'),
        );
        protocolFail('pair_used');
      }
      await _store!.requireAddCodeAdmission(snapshot);
      if ((await _store!.readSnapshot())['listHash'] != snapshot['listHash']) {
        protocolFail('stale_epoch');
      }
      await removeRevokedBinding(qr['binding']);
      _store = storeFor(qr['binding']);
      existing = await _store!.readRecord();
      if (existing.state != ProtocolRecordState.retired) {
        protocolFail('recovery_blocked');
      }
      _wire = null;
    } else if (snapshot?['addCode'] != null) {
      protocolFail('pair_used');
    }
    if (existing.state == ProtocolRecordState.retired) {
      await _store!.replaceRetiredForAddCode(hash);
      _store = storeFor(qr['binding']);
    }
    _wire = null;
    _pushedStatus = null;
    _socketStatusKnown = false;
    _comparisonAcknowledged = false;
    await _save('stateBinding', qr['binding']);
    if (snapshot?['mode'] != null) {
      addCodeEvent(AddCodeOperation.reconcile, 'revoked_binding_replaced');
    }
  }

  Future<List<Map<String, dynamic>>> _chain(
    Map<String, dynamic> pending,
    Map<String, dynamic> offer,
    Map<String, dynamic> qr,
  ) async {
    final chain = <Map<String, dynamic>>[];
    for (
      var pages = 0;
      chain.length < offer['body']['invitation']['body']['epoch'];
      pages++
    ) {
      if (pages == _chainPageLimit) {
        addCodeEvent(
          AddCodeOperation.chain,
          'blocked',
          error: const FormatException('pair_history_too_long'),
          side: 'joiner',
          count: pages,
        );
        await _save('historyTooLong', true);
        await _mailbox?.close();
        _mailbox = null;
        protocolFail('pair_history_too_long');
      }
      final after = chain.length;
      await _send('chain_request', {
        'device': pending['device'],
        'invitation_hash': await TrustedAddCode.hash(
          offer['body']['invitation'],
        ),
        'after_epoch': after,
      }, qr);
      chain.addAll(
        await verifyTrustedAddPage(
          protocolMap(offer['body']['invitation']),
          after,
          await _next('chain_result'),
        ),
      );
    }
    await verifyTrustedAddChain(
      protocolMap(offer['body']['invitation']),
      chain,
    );
    return chain;
  }

  Future<void> _send(
    String operation,
    Map<String, dynamic> body,
    Map<String, dynamic> qr,
  ) async {
    final positive = operation != 'abort';
    final generation = positive ? await _requirePositive() : null;
    _mailbox ??= await connect(qr, _keys!);
    if (positive) await _requirePositive(generation);
    // Refusal uses the signed offer's time. A wall jump must not prevent abort;
    // a joiner cannot create or extend the relay's existing Pair route.
    final frame = await _wire!.seal(
      operation,
      body,
      operation == 'abort' ? qr['issued'] as int : now(),
    );
    if (positive) await _requirePositive(generation);
    _mailbox!.send(frame);
  }

  Future<Map<String, dynamic>> _next(
    String operation, {
    bool notices = false,
  }) async {
    for (var i = 0; i < 32; i++) {
      var frame = await _mailbox!.next();
      final notice = frame['type'] == 'add_code_notice';
      if (frame['type'] == 'error') {
        if ({
          'unsupported_version',
          'unsupported_operation',
          'not_found',
        }.contains(frame['code'])) {
          _show(AddCodePhase.upgradeRequired);
        }
        protocolFail(
          view.phase == AddCodePhase.upgradeRequired
              ? 'upgrade_required'
              : 'unavailable',
        );
      }
      if (frame['type'] == 'add_code_notice') {
        if (!notices) continue;
        frame = {...frame, 'type': 'pair'};
      }
      final payload = await _wire!.open(frame);
      if (payload['operation'] == operation) {
        // Legacy Pair replies also use join_status. Only an authenticated
        // unsolicited notice proves the connector's push support.
        if (notice && operation == 'join_status') _socketStatusKnown = true;
        return protocolMap(payload['body']);
      }
      // Exact earlier responses can be replayed by a reconnected Pair route.
      if (!{
        'chain_result',
        'challenge',
        if (notices) ...['status_changed', 'plan_binding', 'terminal_result'],
      }.contains(payload['operation'])) {
        protocolFail('invalid_shape');
      }
    }
    return protocolFail('limit_exceeded');
  }

  @override
  Future<void> presented() async {
    if (_closed || _rejected || view.phase != AddCodePhase.comparing) return;
    final displayedSession = _session;
    if (_working) addCodeEvent(AddCodeOperation.ready, 'display_pending');
    while (_working) {
      await _workDone!.future;
    }
    // Readiness belongs only to the session that actually painted. Rejection,
    // replacement and disposal invalidate a delayed display callback.
    if (_closed || _rejected || !identical(displayedSession, _session)) {
      addCodeEvent(AddCodeOperation.ready, 'display_retired');
      return;
    }
    _workDone = Completer<void>();
    try {
      try {
        if (view.phase != AddCodePhase.comparing || _rejected) return;
        _deadline!.requireLive();
        final pending = (await _pending())!;
        final qr = protocolMap(
          pending['offer']['body']['invitation']['body']['qr'],
        );
        final op = (await _store!.readSnapshot())['addCode'];
        // Re-publish exact proof after restart before readiness (no new nonce).
        await _send('proof', protocolMap(op['proof']), qr);
        await _requirePositive(op['generation']);
        final ready = await _session!.presented(op['generation']);
        await _send('ready', ready, qr);
        _refresh?.expectPeer(fallback: const Duration(seconds: 5));
        // log-hygiene: ignore addCodeEvent emits the typed error and stable code at this boundary.
      } on Object catch (error) {
        addCodeEvent(AddCodeOperation.ready, 'unavailable', error: error);
        await _recoverConsent();
        if (view.phase != AddCodePhase.upgradeRequired) {
          _unresolved(error: error);
        }
      }
    } finally {
      _finishWork();
    }
  }

  @override
  Future<void> match() async {
    final displayedSession = _session;
    while (_working) {
      await _workDone!.future;
    }
    // Background status must yield to the tap without confirming a replacement
    // comparison that the user has never seen.
    if (_closed || !identical(displayedSession, _session)) {
      addCodeEvent(
        AddCodeOperation.comparison,
        'comparison_retired',
        side: 'joiner',
      );
      return;
    }
    _workDone = Completer<void>();
    try {
      try {
        if (view.phase != AddCodePhase.comparing || _rejected) {
          protocolFail('pair_used');
        }
        _deadline!.requireLive();
        final pending = (await _pending())!;
        final qr = protocolMap(
          pending['offer']['body']['invitation']['body']['qr'],
        );
        final op = (await _store!.readSnapshot())['addCode'];
        await _requirePositive(op['generation']);
        final comparison = await _session!.confirm(op['generation']);
        await _requirePositive(op['generation']);
        _show(AddCodePhase.waiting);
        _refresh?.expectPeer(fallback: const Duration(seconds: 5));
        await _send('comparison', comparison, qr);
        if (automatic) {
          // The signed comparison is queued; a status read cannot add consent.
          // Let peer delivery or the existing fallback reconcile independently
          // so the owner need not wait for B's observation round trip.
          _refresh?.notice();
        } else {
          await _status(pending, qr);
        }
        // log-hygiene: ignore addCodeEvent emits the typed error and stable code at this boundary.
      } on Object catch (error) {
        addCodeEvent(AddCodeOperation.comparison, 'unavailable', error: error);
        await _recoverConsent();
        _unresolved(error: error);
      }
    } finally {
      _finishWork();
    }
  }

  Future<void> _status(
    Map<String, dynamic> pending,
    Map<String, dynamic> qr,
  ) async {
    final pushed = _pushedStatus;
    if (pushed != null) {
      _pushedStatus = null;
      await _applyStatus(pending, qr, pushed);
      return;
    }
    if (_socketStatusKnown &&
        !_rejected &&
        _deadline!.remaining > Duration.zero &&
        _refresh?.idleRead != true) {
      addCodeEvent(
        AddCodeOperation.reconcile,
        'status_coalesced',
        side: 'joiner',
        waitingFor: 'authenticated_evidence',
      );
      return;
    }
    final snapshot = await _store!.readRecord();
    final op = snapshot.snapshot?['addCode'];
    if (op == null) return;
    var request = pending['statusRequest'] as Map<String, dynamic>?;
    var admitted = false;
    if (request == null) {
      // Admission precedes journaling: a refused fresh observation must not
      // become an outstanding retrieval that can spend the reserved reads.
      // Keep six reads for the commit hint after local comparison too; slow
      // membership rotation can otherwise consume the entire allowance.
      final reserve =
          automatic &&
              _statusHints == _observedStatusHints &&
              !_rejected &&
              _deadline!.remaining > Duration.zero
          ? op['localConsent'] == null
                ? 12
                : 6
          : 0;
      _statusAttemptHints = _statusHints;
      if (!await _takeRead(reserve: reserve)) return;
      admitted = true;
      final body = <String, dynamic>{
        'extension': 'trusted_add_code_v1',
        'revision': 6,
        'binding': qr['binding'],
        'pair_id': qr['pair_id'],
        'offer_hash': await TrustedAddCode.hash(pending['offer']),
        'transcript_hash': op['transcript'] == null
            ? null
            : await TrustedAddCode.hash(op['transcript']),
        'device_id': pending['device']['id'],
        'request_id': hex(randomBytes(16)),
      };
      request = {
        'body': body,
        'signature': hex(
          (await _keys!.sign(
            TrustedAddCode.signaturePayload('join-status', body),
          )).bytes,
        ),
      };
      await _save('statusRequest', request);
    }
    final requestId = request['body']['request_id'] as String;
    if (_statusRequestId == requestId &&
        _refresh?.queuedReadScheduled == true &&
        _statusAttemptHints == _statusHints) {
      // Page refreshes and coalesced callbacks share the pending retrieval.
      // A new peer delivery can still bypass its timer immediately.
      addCodeEvent(
        AddCodeOperation.reconcile,
        'status_pending',
        side: 'joiner',
        waitingFor: 'queued_status',
      );
      return;
    }
    if (_statusRequestId != requestId) {
      _statusRequestId = requestId;
      _statusRequestHints = _statusHints;
    }
    // An already submitted immutable request must still be retrievable. An
    // attempted hint is distinct from an observed result: pending/refused
    // reads use their timer, rather than immediately scheduling themselves.
    _statusAttemptHints = _statusHints;
    if (!admitted && !await _takeRead()) return;
    final response = await relay.status(qr['binding'], request);
    final status = await AddCodeStatusWire.open(
      {'type': 'add_code_join_status', 'request': request},
      response,
      recipient: await _keys!.recipient(),
      connectorSign: qr['connector_sign'],
    );
    if (status == null) {
      addCodeEvent(
        AddCodeOperation.reconcile,
        'status_pending',
        side: 'joiner',
        waitingFor: 'queued_status',
      );
      _arm();
      _refresh?.retryQueued();
      return;
    }
    final superseded = _statusRequestHints != _statusHints;
    _observedStatusHints = _statusRequestHints;
    _refresh?.queuedReadComplete();
    _statusRequestId = null;
    await _save('statusRequest', null);
    addCodeEvent(
      AddCodeOperation.reconcile,
      'peer_status_observed',
      side: 'joiner',
      outcome: status['state'],
    );
    final delivered = _pushedStatus;
    _pushedStatus = null;
    await _applyStatus(
      pending,
      qr,
      delivered ?? status,
      superseded: superseded,
    );
  }

  static const _bootstrapReplayLimit = 5;

  bool get _bootstrapLive =>
      !_closed &&
      !_rejected &&
      !view.isTerminal &&
      _deadline!.remaining > Duration.zero;

  Future<void> _replayBootstrap(
    Map<String, dynamic> pending,
    Map<String, dynamic> qr,
  ) async {
    if (!_bootstrapLive) return;
    final snapshot = await _store!.readSnapshot();
    if (snapshot['addCode']?['fence'] != null ||
        snapshot['addCode']?['state'] == 'paired') {
      return;
    }
    // Joining cannot distinguish a lost proof from lost readiness. Replay both
    // in causal order, using only already sealed envelopes. A stored proof or
    // display record alone must never cause a new signature or display consent.
    for (final operation in [AddCodeOperation.proof, AddCodeOperation.ready]) {
      final frame = snapshot['addCodePackets']?[operation.name]?['frame'];
      if (frame == null || !_bootstrapLive) continue;
      final attempt = await local.transaction((s) async {
        final saved = s['joining'];
        if (saved == null ||
            saved['terminal'] == true ||
            saved['rejection'] != null ||
            saved['offerHash'] != pending['offerHash']) {
          return null;
        }
        final counts = protocolMap(
          saved['bootstrapReplayCounts'] ?? <String, dynamic>{},
        );
        final count = counts[operation.name] as int? ?? 0;
        if (count >= _bootstrapReplayLimit) {
          addCodeEvent(
            operation,
            'bootstrap_replay_exhausted',
            side: 'joiner',
            count: count,
            error: const FormatException('limit_exceeded'),
          );
          return null;
        }
        // Spend before sending so a crash or reconnect cannot reset the bound.
        counts[operation.name] = count + 1;
        saved['bootstrapReplayCounts'] = counts;
        return count + 1;
      });
      if (attempt == null || !_bootstrapLive) continue;
      final operationId = nextAddCodeOperationId();
      addCodeEvent(
        operation,
        'bootstrap_replay_started',
        side: 'joiner',
        count: attempt,
        operationId: operationId,
      );
      // The enclosing refresh boundary reports connection/send failures. The
      // mailbox only queues delivery; a later signed status proves progress.
      _mailbox ??= await connect(qr, _keys!);
      if (!_bootstrapLive) return;
      _mailbox!.send(protocolMap(frame));
      addCodeEvent(
        operation,
        'bootstrap_replay_queued',
        side: 'joiner',
        count: attempt,
        operationId: operationId,
      );
    }
  }

  Future<void> _tryAbort(
    Map<String, dynamic> pending,
    Map<String, dynamic>? op, {
    required bool mismatch,
    required String waitingFor,
  }) async {
    try {
      await _sendAbort(pending, op, mismatch: mismatch, waitingFor: waitingFor);
      // log-hygiene: ignore addCodeEvent emits the typed error and stable code at this boundary.
    } on Object catch (error) {
      // Transport absence cannot replace independent signed-result recovery or
      // discard a durable local fence. Both callers continue reconciliation.
      addCodeEvent(
        AddCodeOperation.rejection,
        'unavailable',
        error: error,
        side: 'joiner',
        waitingFor: waitingFor,
      );
    }
  }

  Future<void> _sendAbort(
    Map<String, dynamic> pending,
    Map<String, dynamic>? op, {
    required bool mismatch,
    required String waitingFor,
  }) async {
    addCodeEvent(
      AddCodeOperation.rejection,
      'started',
      side: 'joiner',
      waitingFor: waitingFor,
    );
    final qr = protocolMap(
      pending['offer']['body']['invitation']['body']['qr'],
    );
    final body = <String, dynamic>{
      'extension': 'trusted_add_code_v1',
      'revision': 6,
      'pair_id': qr['pair_id'],
      'offer_hash':
          op?['offerHash'] ?? await TrustedAddCode.hash(pending['offer']),
      'transcript_hash': op?['transcript'] == null
          ? null
          : await TrustedAddCode.hash(op!['transcript']),
      'reason': mismatch ? 'sas_mismatch' : 'user_cancelled',
    };
    final signed = <String, dynamic>{
      'body': body,
      'signature': hex(
        (await _keys!.sign(
          TrustedAddCode.signaturePayload('abort', body),
        )).bytes,
      ),
    };
    await _send('abort', signed, qr);
    addCodeEvent(
      AddCodeOperation.rejection,
      'abort_queued',
      side: 'joiner',
      waitingFor: waitingFor,
    );
  }

  @override
  Future<void> reject({required bool mismatch}) async {
    _rejected = true;
    // Provisional chain verification can inspect an existing installed binding.
    // Only a session owned by this attempt may fence that binding's content.
    if (_session != null) _store?.blockAddCode();
    try {
      final pending = await _pending();
      if (pending == null) {
        _show(AddCodePhase.rejected);
        return;
      }
      Object? intentFailure;
      try {
        await _save('rejection', mismatch ? 'sas_mismatch' : 'user_cancelled');
        _rejectionDurable = true;
      } on Object catch (error) {
        // Still attempt the independent binding journal if the operation
        // journal is unavailable. Neither failure may skip the other fence.
        intentFailure = error;
        addCodeEvent(
          AddCodeOperation.rejection,
          'intent_unavailable',
          error: error,
        );
      }
      if (_session != null) {
        // A reserved ticket can be cancelled before begin() creates a state
        // record. The durable joining journal still fences that attempt.
        final op = (await _store!.readRecord()).snapshot?['addCode'];
        if (op != null) {
          await _session!.reject(op['generation'], mismatch: mismatch);
          _rejectionDurable = true;
        }
        await _tryAbort(
          pending,
          op,
          mismatch: mismatch,
          waitingFor: 'local_rejection',
        );
      }
      if (intentFailure != null) {
        Error.throwWithStackTrace(intentFailure, StackTrace.current);
      }
      _show(AddCodePhase.rejected);
      _arm();
      _refresh?.expectTicket();
      if (!_working) _refresh?.notice();
    } on Object catch (error) {
      addCodeEvent(AddCodeOperation.rejection, 'blocked', error: error);
      _show(
        _deadline?.expired == true
            ? AddCodePhase.unconfirmed
            : AddCodePhase.waiting,
      );
      rethrow;
    }
  }

  @override
  Future<void> check() async {
    if (_closed) return;
    if (_working) {
      _refreshPending = true;
      return;
    }
    _workDone = Completer<void>();
    try {
      await _reconcileArchived();
      final pending = await _pending();
      if (pending != null) {
        if (_rejected && pending['rejection'] == null) {
          await reject(mismatch: false);
        }
        await _resume((await _pending())!);
      }
      // log-hygiene: ignore addCodeEvent emits the typed error and stable code at this boundary.
    } on Object catch (error) {
      addCodeEvent(AddCodeOperation.reconcile, 'unavailable', error: error);
      await _mailbox?.close();
      _mailbox = null;
      if (view.phase != AddCodePhase.upgradeRequired) {
        _unresolved(error: error);
      }
    } finally {
      _finishWork();
    }
  }

  @override
  Future<void> newCode() async {
    if (_working && !view.isTerminal) protocolFail('work_busy');
    // Background receipt reconciliation can publish its terminal result before
    // cleanup releases the service lock. Retirement must join that exact work.
    while (_working) {
      await _workDone!.future;
    }
    _workDone = Completer<void>();
    try {
      await _replaceCode();
    } finally {
      _finishWork();
    }
  }

  @override
  Future<void> close() async {
    _closed = true;
    _refresh?.close();
    await _delivery?.cancel();
    _witnessTimer?.cancel();
    await _witnessLoss?.cancel();
    await _mailbox?.close();
    await _noticeReader;
  }
}
