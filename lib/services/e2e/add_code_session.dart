// SPDX-License-Identifier: MIT
import 'package:cryptography/cryptography.dart';

import 'add_code_diagnostics.dart';
import 'protocol/protocol.dart';
import 'protocol/trusted_add_code.dart';

/// Grouped r6 retains human consent, but cannot outlive its parent's positive
/// work authority. Standalone r6 and unrelated membership operations are free
/// of this extra fence.
void requireGroupedAddCodeCreation(
  SecureProtocolStore store,
  Map<String, dynamic> state, {
  String? pairId,
}) {
  final child = state['addCodeOwner'];
  final group = child?['group_id'];
  if (group == null ||
      pairId != null &&
          child?['offer']?['body']?['invitation']?['body']?['qr']?['pair_id'] !=
              pairId) {
    return;
  }
  final parent = state['addAuto'];
  if (parent?['group'] != group ||
      parent?['creationDisabled'] == true ||
      parent?['fence'] != null ||
      parent?['intent'] != parent?['generation'] ||
      store.isAddAutoRejected(group as String) ||
      store.isAddAutoCreationDisabled(group)) {
    protocolFail('upgrade_required');
  }
}

/// Protected consent for one immutable r6 offer. Network-restored comparison
/// objects cannot create local consent. All acceptance and rejection serialize
/// through the same protected record, including across foreground handles.
///
/// This is a consent-verification building block. A production host must also
/// supply trusted deadline recovery, a rejection-intent journal for uncertain
/// storage writes, and fenced installation/content admission. Wall-clock checks
/// here do not establish those host guarantees.
final class AddCodeSession {
  AddCodeSession({
    required this.store,
    required this.sign,
    required this.owner,
    this.rejectionJournal,
    int Function()? now,
    String Function()? actionId,
  }) : now = now ?? (() => DateTime.now().millisecondsSinceEpoch),
       actionId = actionId ?? (() => hex(randomBytes(16)));

  final SecureProtocolStore store;
  final SecureProtocolStore? rejectionJournal;
  final Future<Signature> Function(List<int>) sign;
  final bool owner;
  final int Function() now;
  final String Function() actionId;
  final int _diagnosticId = nextAddCodeOperationId();
  bool _blocked = false;

  Future<T> _trace<T>(
    AddCodeOperation operation,
    Future<T> Function() action,
  ) async {
    final watch = Stopwatch()..start();
    addCodeEvent(operation, 'started', operationId: _diagnosticId);
    try {
      await recoverRejection();
      final value = await action();
      addCodeEvent(
        operation,
        'ok',
        elapsed: watch.elapsed,
        operationId: _diagnosticId,
      );
      return value;
    } on Object catch (error) {
      addCodeEvent(
        operation,
        'blocked',
        error: error,
        elapsed: watch.elapsed,
        operationId: _diagnosticId,
      );
      rethrow;
    }
  }

  /// The write-ahead intent survives a failed write of the main consent record.
  /// Recovery runs before any restored positive callback or receipt verifier.
  Future<void> recoverRejection() async {
    final journal = await rejectionJournal?.readRecord();
    final intents = journal?.snapshot?['intents'] as Map?;
    if (intents == null || intents.isEmpty) return;
    await store.transaction((s) async {
      final op = s['addCode'];
      final intent = intents[op?['offerHash']];
      if (intent == null) return;
      _blocked = true;
      op['fence'] = intent['reason'];
      op['generation'] = intent['generation'];
      op['localConsent'] = null;
      if (op['state'] != 'rejected_commit') op['state'] = 'rejection_pending';
      s['addCodeContentBlocked'] = true;
    });
  }

  /// A supplies its saved genuine offer; B supplies its verified ticket result.
  Future<int> begin(
    Map<String, dynamic> offer,
    Map<String, dynamic> device,
    List<Map<String, dynamic>> chain,
  ) => _trace(AddCodeOperation.offer, () async {
    final invite = protocolMap(offer['body']['invitation']);
    final qr = protocolMap(invite['body']['qr']);
    await parseTrustedAddInvitation(canonical(invite), now());
    await TrustedAddCode.verifyMessage('offer', offer, qr['connector_sign']);
    if (!owner) await verifyTrustedAddChain(invite, chain);
    if (device['admin'] != false || qr['binding'] != store.binding) {
      protocolFail('scope_mismatch');
    }
    final hash = await TrustedAddCode.hash(offer);
    return store.transaction((s) async {
      final old = s['addCode'];
      if (old != null) {
        if (old['offerHash'] != hash || old['fence'] != null) {
          protocolFail('pair_used');
        }
        return old['generation'] as int;
      }
      if (s['owner'] != null && s['owner'] != invite['body']['owner_key']) {
        protocolFail('untrusted_signer');
      }
      if (owner &&
          (s['listHash'] != invite['body']['list_hash'] ||
              s['list']['body']['epoch'] != invite['body']['epoch'] ||
              chain.length != 1 ||
              canonicalString(chain.single) != canonicalString(s['list']))) {
        protocolFail('stale_epoch');
      }
      if (!owner && s['mode'] != null) protocolFail('pair_used');
      s['addCode'] = {
        'offer': offer,
        'offerHash': hash,
        'device': device,
        'chain': chain,
        'generation': 1,
        'state': 'offered',
        'owner': owner,
        'fence': null,
        'localConsent': null,
      };
      if (!owner) s['addCodeContentBlocked'] = true;
      return 1;
    });
  });

  Map<String, dynamic> _current(
    Map<String, dynamic> s,
    int generation, {
    bool live = true,
  }) {
    final op = protocolMap(s['addCode']);
    if (_blocked || op['fence'] != null || op['generation'] != generation) {
      protocolFail('pair_used');
    }
    if (live && owner) {
      requireGroupedAddCodeCreation(store, s);
      final invitation = op['offer']['body']['invitation']['body'];
      final requester = op['offer']['body']['requester'];
      final members = (s['list']['body']['devices'] as List).where(
        (d) => d['id'] == requester && d['admin'] == true,
      );
      if (s['owner'] != invitation['owner_key'] ||
          s['listHash'] != invitation['list_hash'] ||
          members.length != 1) {
        protocolFail('forbidden');
      }
    }
    if (live) {
      final qr = op['offer']['body']['invitation']['body']['qr'];
      checkProtocolTime(qr['issued'], qr['expires'], now());
    }
    return op;
  }

  /// A verifies both signatures/proofs against its own saved offer. B uses its
  /// saved nonce, generated only after the entire invitation chain verified.
  Future<String> proof(
    Map<String, dynamic> proof,
    int generation, {
    required String deviceNonce,
  }) => _trace(AddCodeOperation.proof, () async {
    return store.transaction((s) async {
      final op = _current(s, generation);
      exact(proof, [
        'transcript',
        'device_proof',
        'connector_proof',
        'device_signature',
        'connector_signature',
      ]);
      final t = protocolMap(proof['transcript']);
      final offer = protocolMap(op['offer']);
      await TrustedAddCode.verifyTranscript(
        offer,
        t,
        protocolMap(op['device']),
        deviceNonce,
        now(),
      );
      final values = await TrustedAddCode.pairValues(
        t,
        offer['body']['invitation']['body']['qr']['secret'],
      );
      for (final k in ['device_proof', 'connector_proof']) {
        requireHex(proof[k], 32);
        if (!constantTimeEqual(unhex(proof[k]), unhex(values[k]!))) {
          protocolFail('invalid_proof');
        }
      }
      for (final role in ['device', 'connector']) {
        await TrustedAddCode.verifyMessage(
          'pair-transcript',
          {'body': t, 'signature': proof['${role}_signature']},
          role == 'device'
              ? op['device']['sign_key']
              : offer['body']['invitation']['body']['qr']['connector_sign'],
        );
      }
      if (op['proof'] != null &&
          canonicalString(op['proof']) != canonicalString(proof)) {
        protocolFail('idempotency_conflict');
      }
      op['proof'] = proof;
      op['transcript'] = t;
      op['state'] = 'comparing';
      _current(s, generation);
      return values['sas']!;
    });
  });

  /// Called only after the comparison widget has actually painted its SAS.
  Future<Map<String, dynamic>> presented(int generation) => _trace(
    AddCodeOperation.ready,
    () => store.transaction((s) async {
      final op = _current(s, generation);
      if (owner || op['proof'] == null) protocolFail('invalid_proof');
      op['ready'] ??= await _signed('ready', {
        'extension': 'trusted_add_code_v1',
        'revision': 6,
        'pair_id': op['offer']['body']['invitation']['body']['qr']['pair_id'],
        'offer_hash': op['offerHash'],
        'transcript_hash': await TrustedAddCode.hash(op['transcript']),
        'device_id': op['device']['id'],
        'displayed': true,
      });
      _current(s, generation);
      return protocolMap(op['ready']);
    }),
  );

  /// A's readiness is an actual signed B assertion, independently verified.
  Future<void> observeReady(Map<String, dynamic> ready, int generation) =>
      _trace(
        AddCodeOperation.ready,
        () => store.transaction((s) async {
          final op = _current(s, generation);
          await TrustedAddCode.verifyMessage(
            'ready',
            ready,
            op['device']['sign_key'],
          );
          correlate(protocolMap(ready['body']), {
            'extension': 'trusted_add_code_v1',
            'revision': 6,
            'pair_id':
                op['offer']['body']['invitation']['body']['qr']['pair_id'],
            'offer_hash': op['offerHash'],
            'transcript_hash': await TrustedAddCode.hash(op['transcript']),
            'device_id': op['device']['id'],
            'displayed': true,
          });
          op['ready'] = ready;
          _current(s, generation);
        }),
      );

  /// B's explicit tap persists the exact signature and local consent together
  /// before any packet can be returned to the transport adapter.
  Future<Map<String, dynamic>> confirm(int generation) => _trace(
    AddCodeOperation.comparison,
    () => store.transaction((s) async {
      final op = _current(s, generation);
      if (owner || op['ready'] == null) protocolFail('invalid_proof');
      if (op['localConsent'] != null) return protocolMap(op['comparison']);
      final body = {
        ...await TrustedAddCode.comparisonContext(
          protocolMap(op['offer']),
          protocolMap(op['transcript']),
        ),
        'sas_commitment': op['offer']['body']['sas_commitment'],
        'confirmation_action_id': actionId(),
      };
      op['comparison'] = await _signed('joiner-comparison', body);
      _current(s, generation);
      op['localConsent'] = generation;
      op['state'] = 'waiting_for_a';
      return protocolMap(op['comparison']);
    }),
  );

  Future<void> observeComparison(
    Map<String, dynamic> comparison,
    int generation,
  ) => _trace(
    AddCodeOperation.comparison,
    () => store.transaction((s) async {
      final op = _current(s, generation);
      if (!owner || op['ready'] == null) protocolFail('invalid_proof');
      await TrustedAddCode.verifyComparison(
        comparison,
        protocolMap(op['offer']),
        protocolMap(op['transcript']),
        now(),
      );
      if (op['comparison'] != null &&
          canonicalString(op['comparison']) != canonicalString(comparison)) {
        protocolFail('idempotency_conflict');
      }
      op['comparison'] = comparison;
      _current(s, generation);
    }),
  );

  /// A cannot save an early tap for automatic submission when B confirms.
  Future<Map<String, dynamic>> approve(int generation) => _trace(
    AddCodeOperation.approval,
    () => store.transaction((s) async {
      final op = _current(s, generation);
      if (!owner || op['comparison'] == null || op['ready'] == null) {
        protocolFail('invalid_proof');
      }
      if (op['localConsent'] != null) return protocolMap(op['approval']);
      final context = await TrustedAddCode.comparisonContext(
        protocolMap(op['offer']),
        protocolMap(op['transcript']),
      );
      final body = {
        ...context,
        'approval_action_id': actionId(),
        'b_confirmation_hash': await TrustedAddCode.hash(op['comparison']),
        'issued': now(),
      };
      final approval = await _signed('approve', body);
      await TrustedAddCode.verifyApproval(
        approval,
        protocolMap(op['comparison']),
        protocolMap(op['offer']),
        protocolMap(op['transcript']),
        now(),
      );
      _current(s, generation);
      op['approval'] = approval;
      op['localConsent'] = generation;
      op['state'] = 'approval_submission_unknown';
      return approval;
    }),
  );

  /// Fence first, then remote abort. A timeout cannot clear local rejection.
  Future<void> reject(int generation, {required bool mismatch}) async {
    _blocked = true;
    store.blockAddCode();
    await _trace(
      AddCodeOperation.rejection,
      () => store.transaction((s) async {
        final op = protocolMap(s['addCode']);
        if (op['fence'] != null) return;
        if (op['generation'] != generation) protocolFail('pair_used');
        await rejectionJournal?.transaction((journal) async {
          final intents = protocolMap(
            journal['intents'] ?? <String, dynamic>{},
          );
          intents[op['offerHash'] as String] = {
            'reason': mismatch ? 'sas_mismatch' : 'user_cancelled',
            'generation': generation + 1,
          };
          journal['intents'] = intents;
        });
        op['fence'] = mismatch ? 'sas_mismatch' : 'user_cancelled';
        op['generation'] = generation + 1;
        op['localConsent'] = null;
        op['state'] = 'rejection_pending';
        s['addCodeContentBlocked'] = true;
      }),
    );
  }

  /// Historical receipt verification never creates consent or uses expiry to
  /// discard keys needed by a commit which already won.
  Future<void> acceptCommitted(
    Map<String, dynamic> result,
    int generation, {
    bool historicalRejected = false,
    String? archivedOfferHash,
  }) => _trace(
    AddCodeOperation.receipt,
    () => store.transaction((s) async {
      Map<String, dynamic> current() {
        if (archivedOfferHash != null && !historicalRejected) {
          protocolFail('forbidden');
        }
        if (!historicalRejected) return _current(s, generation, live: false);
        final op = protocolMap(
          archivedOfferHash == null
              ? s['addCode']
              : s['addCodeHistory']?[archivedOfferHash],
        );
        if (op['fence'] == null || op['generation'] != generation + 1) {
          protocolFail('pair_used');
        }
        return op;
      }

      final op = current();
      if ((!historicalRejected && op['localConsent'] != generation) ||
          op['comparison'] == null ||
          op['proof'] == null ||
          op['ready'] == null) {
        protocolFail('comparison_required');
      }
      if (op['state'] == 'paired') {
        if (canonicalString(op['result']) != canonicalString(result)) {
          protocolFail('idempotency_conflict');
        }
        return;
      }
      final offer = protocolMap(op['offer']);
      final t = protocolMap(op['transcript']);
      final invite = protocolMap(offer['body']['invitation']);
      final connector = invite['body']['qr']['connector_sign'] as String;
      final comparison = protocolMap(op['comparison']);
      final approval = protocolMap(result['approval']);
      final plan = protocolMap(result['plan_binding']);
      final receipt = protocolMap(result['receipt']);
      final list = protocolMap(result['list']);
      await TrustedAddCode.verifyMessage(
        'joiner-comparison',
        comparison,
        op['device']['sign_key'],
      );
      final context = await TrustedAddCode.comparisonContext(offer, t);
      correlate(protocolMap(comparison['body']), {
        ...context,
        'sas_commitment': offer['body']['sas_commitment'],
      });
      await TrustedAddCode.verifyMessage(
        'approve',
        approval,
        invite['body']['owner_key'],
      );
      correlate(protocolMap(approval['body']), {
        ...context,
        'b_confirmation_hash': await TrustedAddCode.hash(comparison),
      });
      if (approval['body']['issued'] < invite['body']['qr']['issued'] ||
          approval['body']['issued'] >= context['expires']) {
        protocolFail('pair_expired');
      }
      if (owner &&
          canonicalString(op['approval']) != canonicalString(approval)) {
        protocolFail('scope_mismatch');
      }
      await TrustedAddCode.verifyMessage('plan-binding', plan, connector);
      final p = protocolMap(plan['body']);
      final binding = <String, dynamic>{
        for (final k in [
          'extension',
          'revision',
          'binding',
          'pair_id',
          'offer_hash',
          'invitation_hash',
          'transcript_hash',
          'device',
          'expires',
        ])
          k: context[k],
        'approval_hash': await TrustedAddCode.hash(approval),
        'b_confirmation_hash': await TrustedAddCode.hash(comparison),
        'predecessor_epoch': context['epoch'],
        'predecessor_hash': context['list_hash'],
        'next_epoch': (context['epoch'] as int) + 1,
      };
      correlate(p, binding);
      final chain = (op['chain'] as List).map(protocolMap).toList();
      if (!owner) await verifyTrustedAddChain(invite, chain);
      await verifyDeviceList(list, context['owner_key'], chain.last);
      final previousDevices = chain.last['body']['devices'] as List;
      final nextDevices = list['body']['devices'] as List;
      if (nextDevices.length != previousDevices.length + 1) {
        protocolFail('scope_mismatch');
      }
      for (final survivor in previousDevices) {
        final next = nextDevices.where((d) => d['id'] == survivor['id']);
        if (next.length != 1 || next.single['admin'] != survivor['admin']) {
          protocolFail('scope_mismatch');
        }
      }
      final added = (list['body']['devices'] as List).where(
        (d) => d['id'] == op['device']['id'],
      );
      if (added.length != 1 ||
          canonicalString(added.single) != canonicalString(op['device'])) {
        protocolFail('scope_mismatch');
      }
      await TrustedAddCode.verifyMessage('commit-receipt', receipt, connector);
      correlate(protocolMap(receipt['body']), {
        ...binding
          ..remove('device')
          ..remove('expires')
          ..remove('next_epoch'),
        'plan_id': p['plan_id'],
        'plan_binding_hash': await TrustedAddCode.hash(plan),
        'device_id': op['device']['id'],
        'epoch': list['body']['epoch'],
        'list_hash': await TrustedAddCode.hash(list),
        'state': 'committed',
      });
      current();
      op['result'] = result;
      op['state'] = historicalRejected ? 'rejected_commit' : 'paired';
      if (!owner && !historicalRejected) {
        for (final predecessor in chain) {
          await pinDeviceList(s, predecessor, context['owner_key']);
        }
        await pinDeviceList(s, list, context['owner_key']);
        s['addCodeContentBlocked'] = false;
      }
      current();
    }),
  );

  Future<Map<String, dynamic>> _signed(
    String kind,
    Map<String, dynamic> body,
  ) async => {
    'body': body,
    'signature': hex(
      (await sign(TrustedAddCode.signaturePayload(kind, body))).bytes,
    ),
  };

  /// Checks only named immutable fields; exact shapes are validated by helpers.
  static void correlate(
    Map<String, dynamic> actual,
    Map<String, dynamic> expected,
  ) {
    for (final e in expected.entries) {
      if (canonicalString(actual[e.key]) != canonicalString(e.value)) {
        protocolFail('scope_mismatch');
      }
    }
  }
}
