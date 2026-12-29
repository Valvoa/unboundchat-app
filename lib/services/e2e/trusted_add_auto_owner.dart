// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../features/e2e/application/add_code_controller.dart';
import 'add_code_deadline.dart';
import 'add_code_diagnostics.dart';
import 'add_code_owner.dart';
import 'add_code_refresh.dart';
import 'protocol/protocol.dart';
import 'protocol/trusted_add_auto.dart';
import 'protocol/trusted_add_code.dart';
import 'trusted_add_auto_diagnostics.dart';
import 'trusted_add_auto_relay.dart';
import 'trusted_add_auto_session.dart';
import 'trusted_add_auto_wire.dart';
import 'trusted_add_auto_evidence_reader.dart';

part 'trusted_add_auto_owner_legacy.dart';

typedef AddAutoAppRequest =
    Future<Map<String, dynamic>> Function(
      String operation,
      Map<String, dynamic> body,
      String requestId,
    );

/// The Add action creates the only owner witness. Push and fetched authorization
/// enter the same protected verifier; neither can create a replacement intent.
final class TrustedAddAutoOwner
    implements AddCodeActions, AddCodeForegroundActions {
  TrustedAddAutoOwner({
    required this.store,
    required this.keys,
    required this.relay,
    required this.eligible,
    required this.history,
    required this.request,
    required this.frame,
    required this.rotate,
    int Function()? now,
    this.automatic = true,
    this.legacy,
    String? deadlineNamespace,
  }) : now = now ?? (() => DateTime.now().millisecondsSinceEpoch) {
    session = TrustedAddAutoSession(
      store: store,
      owner: true,
      sign: (b) => keys.sign(b, owner: true),
      signEndpoint: keys.sign,
      now: this.now,
      deadlineNamespace: deadlineNamespace ?? 'r7_owner_${store.binding}',
    );
  }
  final SecureProtocolStore store;
  final BindingKeys keys;
  final TrustedAddAutoRelay relay;
  final Future<bool> Function() eligible;
  final Future<List<Map<String, dynamic>>> Function() history;
  final AddAutoAppRequest request;
  final Future<Map<String, dynamic>> Function(Map<String, dynamic>) frame;
  final Future<void> Function(
    String,
    Map<String, dynamic>,
    Future<void> Function(),
  )
  rotate;
  final int Function() now;
  final bool automatic;
  final AddCodeOwner? legacy;
  late final TrustedAddAutoSession session;
  @override
  void Function() onChanged = () {};
  @override
  AddCodeView get view => _usingLegacy ? legacy!.view : _view;
  AddCodeView _view = const AddCodeView(AddCodePhase.creating, automatic: true);
  bool _usingLegacy = false;
  AddCodeRefresh? _refresh;
  StreamSubscription<void>? _delivery, _legacyDelivery;
  Future<void>? _working;
  Future<void>? _rotation;
  bool _closed = false;
  bool _unsavedStartFailed = false;
  bool _foreground = false;
  bool _checkQueued = false;
  late final _flow = AddAutoFlow(AddAutoSide.owner);
  StreamSubscription<void>? _reconnections;
  StreamSubscription<AddCodeDeadline>? _witnessLoss;

  Future<Map<String, dynamic>?> _op() async =>
      (await store.readRecord()).snapshot?['addAuto'] as Map<String, dynamic>?;
  void _show(AddCodePhase phase, Map<String, dynamic> op, {String code = ''}) {
    if (_closed) return;
    final evidence = op['committedEvidence']?['body'];
    _view = AddCodeView(
      phase,
      automatic: true,
      code: code,
      remaining: AddCodeDeadline.recover(
        '${session.deadlineNamespace}_${op['group']}',
        op['expires'],
        now,
      ).remaining,
      deviceId: evidence?['receipt']?['body']?['device']?['id'],
      verifiedDeviceName: evidence?['metadata']?['body']?['name'],
      localRejectionDurable: op['fence'] != null,
      terminal: phase == AddCodePhase.unavailable ? true : null,
    );
    if (_view.isTerminal) _flow.phase(AddAutoPhase.uiTerminal);
    onChanged();
  }

  // These fields are saved only by the evidence verifier. A later rejection
  // can replace the state label while retaining the proven historical outcome.
  AddCodePhase? _provenPhase(Map<String, dynamic> op) {
    if (op['state'] == 'paired') return AddCodePhase.added;
    if (op['state'] == 'membership_superseded') {
      return AddCodePhase.unavailable;
    }
    if (op['state'] == 'noncommitted' || op['terminal'] != null) {
      return AddCodePhase.cancelled;
    }
    if (op['state'] == 'rejected_commit' || op['committedEvidence'] != null) {
      return op['fence'] != null || op['state'] == 'rejected_commit'
          ? AddCodePhase.addedBeforeCancel
          : AddCodePhase.added;
    }
    return null;
  }

  void _arm(Map<String, dynamic> op) {
    if (!automatic ||
        _closed ||
        _provenPhase(op) != null ||
        op['state'] == 'legacy_terminal') {
      return;
    }
    _refresh ??=
        AddCodeRefresh(
            refresh: () => _check(catchUp: false),
            side: 'owner',
            queuedReadDelays: trustedAddAutoPendingReadDelays,
          )
          ..setForeground(_foreground)
          ..start();
    _delivery ??= AddCodeDelivery.evidence(
      store.binding,
      op['group'],
    ).map((_) {}).listen((_) => _refresh?.notice());
    final sibling =
        op['bundle']?['r6_offer']?['body']?['invitation']?['body']?['qr']?['pair_id'];
    if (sibling != null) {
      _legacyDelivery ??= AddCodeDelivery.watch(store.binding, sibling).listen((
        _,
      ) {
        _catchUp = true;
        _refresh?.notice();
      });
    }
    _reconnections ??= AddCodeDelivery.reconnections(store.binding, op['group'])
        .listen((_) {
          _catchUp = true;
          _refresh?.notice();
        });
    _witnessLoss ??= AddCodeDeadline.losses.listen((_) => _refresh?.notice());
  }

  Future<void> _run(Future<void> Function() work) {
    if (_closed) return Future.value();
    if (_working != null) return _working!;
    final future = () async {
      final trace = AddAutoTrace(AddAutoOperation.read, AddAutoSide.owner);
      try {
        await work();
        trace.finish();
        // log-hygiene: ignore AddAutoTrace.failed emits the registered operation outcome, typed error and stable content-free code.
      } on Object catch (error) {
        trace.failed(error);
        final op = await _op();
        if (op != null) {
          _show(AddCodePhase.unknown, op);
        } else if (!_closed) {
          _unsavedStartFailed = true;
          // No saved intent means no external mutation needs reconciliation.
          final phase =
              error is FormatException && error.message == 'upgrade_required'
              ? AddCodePhase.upgradeRequired
              : AddCodePhase.unavailable;
          _view = AddCodeView(
            phase,
            automatic: true,
            // Unavailable uses the existing could-not-start frame. Marking it
            // terminal would instead render the peer-cancelled message.
            terminal: phase == AddCodePhase.upgradeRequired,
          );
          _flow.phase(AddAutoPhase.uiTerminal);
          onChanged();
        }
      } finally {
        final op = await _op();
        if (op != null) _arm(op);
      }
    }();
    _working = future.whenComplete(() {
      _working = null;
      if (_checkQueued) {
        _checkQueued = false;
        _refresh?.notice();
      }
    });
    return _working!;
  }

  @override
  Future<void> start() => _run(_start);

  Future<void> _start() async {
    _unsavedStartFailed = false;
    _flow.phase(AddAutoPhase.discovery);
    final saved = await _op();
    if (saved == null) await _create();
    final op = (await _op())!;
    _arm(op);
    await _advance(op, catchUp: saved != null);
  }

  Future<void> _create() async {
    if (!await eligible()) protocolFail('upgrade_required');
    _flow.phase(AddAutoPhase.chain);
    final chain = await history();
    final state = await store.readSnapshot();
    final code = await TrustedAddCode.generate();
    final parsed = await TrustedAddCode.parse(code);
    final who = await keys.publicDevice();
    final rb = {
      'origin': relay.origin.origin,
      'locator': parsed['locator'],
      'record_id': hex(randomBytes(16)),
      'record_salt': hex(randomBytes(16)),
    };
    final sibling = {
      ...rb,
      'record_id': hex(randomBytes(16)),
      'record_salt': hex(randomBytes(16)),
    };
    final action6 = hex(randomBytes(16));
    final body6 = {
      'extension': 'trusted_add_code_v1',
      'revision': 6,
      ...sibling,
      'binding': store.binding,
      'requester': who['id'],
      'clientActionId': action6,
      'epoch': state['list']['body']['epoch'],
      'list_hash': state['listHash'],
      'owner_key': state['owner'],
      'admin': false,
    };
    final issued = now();
    final body = {
      ...TrustedAddAuto.mode,
      'group_id': hex(randomBytes(16)),
      ...rb,
      'issued': issued,
      'expires': issued + 120000,
      'binding': store.binding,
      'requester': who['id'],
      'action_id': hex(randomBytes(16)),
      'predecessor_epoch': state['list']['body']['epoch'],
      'predecessor_hash': state['listHash'],
      'owner_key': state['owner'],
      'admin': false,
      'r6_record': sibling,
      'r6_action_id': action6,
    };
    final creation = {
      ...TrustedAddAuto.mode,
      'group_id': body['group_id'],
      'request': {
        'body': body,
        'signature': hex(
          (await keys.sign(
            TrustedAddAuto.signaturePayload('offer-request', body),
            owner: true,
          )).bytes,
        ),
      },
      'r6_request': {
        'body': body6,
        'signature': hex(
          (await keys.sign(
            TrustedAddCode.signaturePayload('offer-request', body6),
            owner: true,
          )).bytes,
        ),
      },
    };
    // Save the lifetime read recipient before the network can reserve a group.
    await keys.retainAddAutoReadKey(body['group_id'] as String);
    await session.create(creation, code, chain);
  }

  Future<Map<String, dynamic>> _request(
    String operation,
    Map<String, dynamic> body,
  ) async {
    final id = await store.transaction((s) async {
      final op = s['addAuto'];
      final ids = protocolMap(op['appIds'] ?? <String, dynamic>{});
      final id = ids[operation] ?? hex(randomBytes(16));
      ids[operation] = id;
      op['appIds'] = ids;
      return id as String;
    });
    final reply = await request(operation, body, id);
    if (operation == 'trusted_add_auto_authorization_get') {
      // A completed observation may be cached as null forever by C. An
      // unknown outcome keeps its ID; a received observation permits a new ID.
      await store.transaction((s) async {
        if (s['addAuto']['appIds']?[operation] == id) {
          s['addAuto']['appIds'].remove(operation);
        }
      });
    }
    return reply;
  }

  Future<void> _advance(
    Map<String, dynamic> initial, {
    bool catchUp = false,
  }) async {
    var op = initial;
    if (op['selectedRevision'] == 6) {
      if (!await eligible()) await session.disableCreation();
      await _resumeLegacy(op);
      return;
    }
    final proven = _provenPhase(op);
    if (proven != null) {
      _show(proven, op);
      _refresh?.close();
      return;
    }
    final lostWitness =
        AddCodeDeadline.recover(
          '${session.deadlineNamespace}_${op['group']}',
          op['expires'],
          now,
        ).remaining <=
        Duration.zero;
    if (lostWitness && op['fence'] == null) {
      await session.reconcileOnly();
      op = (await _op())!;
      // Local proof of no exposure remains valid after offer expiry.
      if (op['state'] == 'noncommitted') {
        _show(AddCodePhase.cancelled, op);
        _refresh?.close();
        return;
      }
    }
    // Expiry removes the live code immediately, even if reconciliation is
    // queued or returns pending. It is not proof that enrollment did not commit.
    if (lostWitness) _show(AddCodePhase.unknown, op);
    // Historical outcome authority survives a head/transport change. Read it
    // before gateway recovery: commit itself replaces that gateway. Positive
    // work still rechecks eligibility at approval and at the rotation fence.
    if (op['approvalAcknowledged'] == true) {
      await _read();
      op = (await _op())!;
      if (_view.isTerminal ||
          _rotation != null &&
              op['fence'] == null &&
              op['creationDisabled'] != true &&
              !lostWitness) {
        return;
      }
    } else if (!await eligible()) {
      await session.disableCreation();
    }
    op = (await _op())!;
    if (op['fence'] != null || op['creationDisabled'] == true || lostWitness) {
      if (op['fence'] == null && !lostWitness) {
        await session.reconcileOnly(reason: AddAutoFailure.upgradeRequired);
      }
      op = (await _op())!;
      if (op['state'] == 'noncommitted') {
        _show(AddCodePhase.cancelled, op);
        _refresh?.close();
      } else {
        await _cancelAndRead();
      }
      return;
    }
    final generation = op['generation'] as int;
    if (op['bundle'] == null) {
      final bundle =
          op['notices']?['offer_bundle']?['body'] ??
          await _request('trusted_add_auto_offer', protocolMap(op['creation']));
      await session.publication(protocolMap(bundle), generation);
      op = (await _op())!;
    }
    if (op['stored'] == null) {
      // Inspect precedes exact replay on an unknown publication. Registered is
      // not published; only creation-ready work may finish its original Put.
      if (op['putAttempted'] == true) {
        final inspected = await frame({
          'type': 'add_auto_group_inspect',
          'group_id': op['group'],
          'route_hash': op['put']['route_hash'],
        });
        if (inspected['state'] == 'published') {
          await session.stored({
            'type': 'add_auto_group_stored',
            'group_id': op['group'],
            'route_hash': inspected['route_hash'],
            'r6_record_hash': inspected['r6_record_hash'],
            'r7_record_hash': inspected['r7_record_hash'],
          }, generation);
        } else if (inspected['state'] == 'closed') {
          await _read();
          return;
        }
      }
      op = (await _op())!;
      if (op['stored'] == null) {
        if (!await eligible()) {
          await session.disableCreation();
          await _read();
          return;
        }
        await store.transaction((s) async {
          s['addAuto']['putAttempted'] = true;
        });
        await session.stored(await frame(protocolMap(op['put'])), generation);
      }
    }
    op = (await _op())!;
    final ready = op['notices']?['group_ready']?['body'];
    if (ready != null && op['ready'] == null) {
      await session.ready(protocolMap(ready), generation);
    }
    final code = await session.visibleCode(generation);
    if (code != null) {
      _show(AddCodePhase.showingCode, (await _op())!, code: code);
    }
    op = (await _op())!;
    if (op['authorization'] == null) {
      final pushed = op['notices']?['authorization']?['body'];
      final fetched = pushed == null && (catchUp || !automatic)
          ? await _request('trusted_add_auto_authorization_get', {
              ...TrustedAddAuto.mode,
              'group_id': op['group'],
              'binding': store.binding,
            })
          : null;
      final authorization = pushed ?? fetched?['authorization'];
      if (authorization != null) {
        _flow.phase(AddAutoPhase.proof);
        if (!await eligible()) {
          await session.disableCreation();
          await _read();
          return;
        }
        await session.authorize(protocolMap(authorization), generation);
      } else if ((catchUp ||
              !automatic ||
              (_refresh?.idleRead ?? false) ||
              op['evidenceRequest'] != null ||
              op['notices']?['status_changed'] != null) &&
          await _legacyWinner(
            op,
            urgent: catchUp || op['notices']?['status_changed'] != null,
          )) {
        return;
      }
    }
    op = (await _op())!;
    if (op['approval'] != null && op['approvalAcknowledged'] != true) {
      _flow.phase(AddAutoPhase.approval);
      // A lost App reply cannot replace the signed approval or its action.
      if (!await eligible()) {
        await session.disableCreation();
        await _read();
        return;
      }
      final approval = await session.authorize(
        protocolMap(op['authorization']),
        generation,
      );
      final result = await _request('trusted_add_auto_approve', approval);
      if (result['approval_hash'] != await TrustedAddAuto.hash(approval)) {
        protocolFail('receipt_mismatch');
      }
      await store.transaction((s) async {
        s['addAuto']['approvalAcknowledged'] = true;
      });
      op = (await _op())!;
    }
    final start = op['notices']?['plan_start']?['body'];
    if (start != null && op['start'] == null) {
      await session.planStart(protocolMap(start), generation);
    }
    op = (await _op())!;
    if (op['approval'] != null) {
      _flow.phase(AddAutoPhase.commit);
      _show(AddCodePhase.waiting, op);
      if (_rotation == null) {
        // Commit may replace the runtime actor. Keep foreground receipt reads
        // independent of reconnect, conversation load and this rotation task.
        _rotation = _rotate(op, generation);
        unawaited(
          _rotation!.whenComplete(() {
            _rotation = null;
            _refresh?.notice();
          }),
        );
      }
    }
    if (catchUp ||
        !automatic ||
        op['approval'] != null ||
        op['evidenceRequest'] != null ||
        op['notices']?['evidence'] != null ||
        op['notices']?['status_changed'] != null ||
        (_refresh?.idleRead ?? false)) {
      await _read();
    }
  }

  Future<void> _rotate(Map<String, dynamic> op, int generation) async {
    final trace = AddAutoTrace(AddAutoOperation.plan, AddAutoSide.owner);
    try {
      await rotate(
        op['pairId'],
        protocolMap(op['authorization']['proof']['transcript']['device']),
        () async {
          if (!await eligible()) {
            await session.disableCreation();
            protocolFail('upgrade_required');
          }
          await session.authorize(protocolMap(op['authorization']), generation);
        },
      );
      trace.finish();
      // log-hygiene: ignore AddAutoTrace.failed emits the registered operation outcome, typed error and stable content-free code.
    } on Object catch (error) {
      trace.failed(error);
    }
  }

  Future<void> _cancelAndRead() async {
    final op = (await _op())!;
    if (op['cancel'] != null && op['cancelAcknowledged'] != true) {
      final trace = AddAutoTrace(AddAutoOperation.cancel, AddAutoSide.owner);
      try {
        await _request('trusted_add_auto_cancel', protocolMap(op['cancel']));
        await store.transaction(
          (s) async => s['addAuto']['cancelAcknowledged'] = true,
        );
        trace.finish();
        // log-hygiene: ignore AddAutoTrace.failed emits the registered operation outcome, typed error and stable content-free code.
      } on Object catch (error) {
        trace.failed(error);
      }
    }
    await _read();
  }

  Future<void> _read() async {
    var op = (await _op())!;
    // Original A's predecessor authorization lasts for the binding lifetime.
    // Offer expiry fences creation, never historical outcome reconciliation.
    final generation = (op['intent'] ?? (op['generation'] as int) - 1) as int;
    final saved = op['evidenceRequest'];
    final arrived = op['notices']?['evidence']?['body'];
    final arrivedForSavedRequest =
        saved != null &&
        arrived != null &&
        canonicalString(arrived['body']['request']) ==
            canonicalString(saved['body']);
    // Cache expiry requires a fresh network observation, but cannot discard
    // an already arrived result for our exact saved request before its full
    // verifier runs. No expired ID is sent again and no lease is renewed here.
    final request = arrivedForSavedRequest
        ? protocolMap(saved)
        : await session.evidenceRequest(generation);
    if (arrivedForSavedRequest) {
      addCodeEvent(
        AddCodeOperation.reconcile,
        'evidence_push_reused',
        side: 'owner',
      );
    }
    op = (await _op())!;
    final pushed = op['notices']?['evidence']?['body'];
    final hasPush =
        pushed != null &&
        canonicalString(pushed['body']['request']) ==
            canonicalString(request['body']);
    final evidence = hasPush
        ? protocolMap(pushed)
        : await trustedAddAutoEvidenceReader.read(
            store: store,
            request: request,
            side: 'owner',
            acceptPushedEvidence: true,
            reserve:
                op['approval'] == null &&
                    op['creationDisabled'] != true &&
                    op['fence'] == null
                ? 6
                : 0,
            idle: _refresh?.idleRead ?? false,
            idleInterval: const Duration(seconds: 5),
            fetch: () async {
              // A push can activate successor keys while this read is open.
              // Capture its saved recipient before starting the exchange.
              final recipient = await keys.addCodeEvidenceRecipient(
                request['body']['plan_id'] ?? op['group'],
                request['body']['recipient'],
              );
              return openTrustedAddAutoEvidence(
                request,
                await relay.evidence(
                  store.binding,
                  request,
                  // One existing HTTP waiter receives the durable terminal
                  // result even if epoch activation retires the member socket.
                  // Before approval, keep authorization progress independent.
                  waitMs: op['approvalAcknowledged'] == true ? 25000 : 0,
                ),
                recipient: recipient,
                connectorSign:
                    op['chain'].last['body']['connector']['sign_key'],
              );
            },
          );
    if (evidence == null) {
      _refresh?.retryQueued();
      return;
    }
    _refresh?.queuedReadComplete();
    final result = await session.evidence(evidence, generation);
    op = (await _op())!;
    if (result == 'committed') {
      await keys.activatePinned(store);
      _show(AddCodePhase.added, op);
      _refresh?.close();
    } else if (result == 'noncommitted') {
      _show(AddCodePhase.cancelled, op);
      _refresh?.close();
    } else if (result == 'membership_superseded') {
      _show(AddCodePhase.unavailable, op);
      _refresh?.close();
    } else if (result == 'local_rejected') {
      _show(AddCodePhase.addedBeforeCancel, op);
      _refresh?.close();
    } else if (op['fence'] != null) {
      _show(AddCodePhase.unknown, op);
    }
  }

  bool _catchUp = false;
  Future<void> _check({required bool catchUp}) {
    _catchUp = _catchUp || catchUp;
    if (_working != null) _checkQueued = true;
    return _run(() async {
      final recover = catchUp || _catchUp;
      _catchUp = false;
      final op = await _op();
      if (op != null) {
        await _advance(op, catchUp: recover);
      } else if (!_closed &&
          _view.phase == AddCodePhase.unavailable &&
          !_view.isTerminal) {
        // Retry only a start that failed before saving an intent. Keep this
        // inside _run so repeated checks share the same creation attempt.
        _view = const AddCodeView(AddCodePhase.creating, automatic: true);
        onChanged();
        await _start();
      }
    });
  }

  @override
  Future<void> check() {
    if (_working != null) _checkQueued = true;
    return _check(catchUp: true);
  }

  @override
  Future<void> reject({required bool mismatch}) async {
    if (!_closed && _unsavedStartFailed && _working == null) {
      final saved = await _op();
      // Only an idle, unsaved early failure has nothing left to fence. Recheck
      // after storage I/O: start/check may have begun a creation meanwhile.
      // Skip blockAddAuto entirely, including its blockAddCode side effects,
      // so neither the shared pending fence nor the handle poisons the next Add.
      if (saved == null &&
          !_closed &&
          _working == null &&
          _unsavedStartFailed) {
        // Keep the failure state: overlapping and later cancels have no work
        // to fence either, even after the view becomes cancelled.
        _view = const AddCodeView(AddCodePhase.cancelled, automatic: true);
        _flow.phase(AddAutoPhase.uiTerminal);
        onChanged();
        return;
      }
    }
    store.blockAddAuto();
    final op = await _op();
    if (op == null) {
      if (!_closed &&
          {
            AddCodePhase.unavailable,
            AddCodePhase.upgradeRequired,
          }.contains(_view.phase)) {
        _view = const AddCodeView(AddCodePhase.cancelled, automatic: true);
        _flow.phase(AddAutoPhase.uiTerminal);
        onChanged();
      }
      return;
    }
    await session.reject(op['generation']);
    if (_usingLegacy) await legacy!.reject(mismatch: mismatch);
    _show(AddCodePhase.unknown, (await _op())!);
    _refresh?.notice();
  }

  @override
  Future<void> newCode() async {
    if (_working != null) await _working;
    final op = await _op();
    if (op != null) {
      if (op['selectedRevision'] == 6) {
        await legacy!.retireGroupedSibling(op['group'] as String);
      }
      if (op['fence'] == null &&
          ![
            'paired',
            'noncommitted',
            'legacy_terminal',
            'membership_superseded',
          ].contains(op['state'])) {
        await session.reject(op['generation']);
      }
      await store.transaction((s) async {
        final history = protocolMap(s['r7OwnerHistory'] ?? <String, dynamic>{});
        if (history.length >= 4096) protocolFail('limit_exceeded');
        history[op['group']] = s.remove('addAuto');
        s['r7OwnerHistory'] = history;
      });
    }
    await close();
  }

  @override
  Future<void> submit(String input) async => protocolFail('forbidden');
  @override
  Future<void> presented() async {}
  @override
  Future<void> match() =>
      traceAddAuto(AddAutoOperation.authorize, AddAutoSide.owner, () async {
        if (!_usingLegacy) protocolFail('forbidden');
        if (!await eligible()) {
          await session.disableCreation();
          protocolFail('upgrade_required');
        }
        await legacy!.match();
      });
  @override
  void setForeground(bool visible) {
    _foreground = visible;
    _refresh?.setForeground(visible);
    if (_usingLegacy) legacy!.setForeground(visible);
  }

  @override
  Future<void> close() async {
    _closed = true;
    _unsavedStartFailed = false;
    _refresh?.close();
    await _delivery?.cancel();
    await _legacyDelivery?.cancel();
    await _reconnections?.cancel();
    await _witnessLoss?.cancel();
    if (_usingLegacy) await legacy!.close();
  }
}
