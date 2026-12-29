// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:cryptography/cryptography.dart';

import 'add_code_deadline.dart';
import 'add_code_wire.dart' show padAddCode;

import 'protocol/protocol.dart';
import 'protocol/trusted_add_auto.dart';
import 'protocol/trusted_add_auto_adapter.dart';
import 'protocol/trusted_add_auto_refusal.dart';
import 'protocol/trusted_add_auto_terminal.dart';
import 'protocol/trusted_add_code.dart';
import 'trusted_add_auto_diagnostics.dart';
import 'trusted_add_auto_evidence_reader.dart';
import 'trusted_add_auto_event.dart';

part 'trusted_add_auto_joiner_session.dart';
part 'trusted_add_auto_evidence_session.dart';
part 'trusted_add_auto_chain_session.dart';
part 'trusted_add_auto_recovery_session.dart';

/// Protected r7 intent and immutable publication/approval journal. Network
/// objects never create a local creation or scan witness. All positive work
/// and cancellation serialize through the same protected record generation.
final class TrustedAddAutoSession {
  TrustedAddAutoSession({
    required this.store,
    required this.sign,
    Future<Signature> Function(List<int>)? signEndpoint,
    required this.owner,
    required this.now,
    String Function()? nonce,
    this.deadlineNamespace = 'r7',
    this.readPins,
    this.archivedOwnerGroup,
    TrustedAddAutoEvidenceReader? evidenceReader,
  }) : nonce = nonce ?? (() => hex(randomBytes(32))),
       signEndpoint = signEndpoint ?? sign,
       evidenceReader = evidenceReader ?? trustedAddAutoEvidenceReader;
  final SecureProtocolStore store;
  final TrustedAddAutoEvidenceReader evidenceReader;
  final Future<Signature> Function(List<int>) sign;
  final bool owner;
  final Future<Signature> Function(List<int>) signEndpoint;
  final int Function() now;
  final String Function() nonce;
  final String deadlineNamespace;
  final Future<Map<String, dynamic>?> Function(String binding)? readPins;

  /// Rejected history may reconcile, but cannot replace the foreground row.
  final String? archivedOwnerGroup;
  Map<String, dynamic> _evidenceOperation(Map<String, dynamic> state) {
    final group = archivedOwnerGroup;
    if (group == null) return protocolMap(state['addAuto']);
    final op = protocolMap(state['r7OwnerHistory']?[group]);
    if (!owner ||
        op['owner'] != true ||
        op['fence'] == null ||
        op['group'] != group) {
      protocolFail('intent_invalidated');
    }
    return op;
  }

  Map<String, dynamic> _readContext(
    Map<String, dynamic> state,
    int generation,
  ) {
    final op = _evidenceOperation(state);
    if (owner ||
        (op['generation'] != generation &&
            op['generation'] != generation + 1)) {
      protocolFail('intent_invalidated');
    }
    return op;
  }

  bool _blocked = false;
  AddAutoSide get side => owner ? AddAutoSide.owner : AddAutoSide.joiner;
  SecureProtocolStore get journal =>
      store.related(ProtocolRecord.addCodeRejection);

  Future<T> _trace<T>(AddAutoOperation op, Future<T> Function() action) =>
      traceAddAuto(op, side, action);
  static void match(
    Map<String, dynamic> actual,
    Map<String, dynamic> expected,
  ) {
    for (final e in expected.entries) {
      if (canonicalString(actual[e.key]) != canonicalString(e.value)) {
        protocolFail('scope_mismatch');
      }
    }
  }

  Future<Map<String, dynamic>> _signed(
    String kind,
    Map<String, dynamic> body,
  ) async => {
    'body': body,
    'signature': hex(
      (await sign(TrustedAddAuto.signaturePayload(kind, body))).bytes,
    ),
  };
  Future<Map<String, dynamic>> _endpointSigned(
    String kind,
    Map<String, dynamic> body,
  ) async => {
    'body': body,
    'signature': hex(
      (await signEndpoint(TrustedAddAuto.signaturePayload(kind, body))).bytes,
    ),
  };
  AddCodeDeadline _deadline(Map<String, dynamic> op) => AddCodeDeadline.recover(
    '${deadlineNamespace}_${op['group']}',
    op['expires'],
    now,
  );
  Future<Map<String, dynamic>> _current(
    Map<String, dynamic> state,
    int generation, {
    bool live = true,
  }) async {
    final op = protocolMap(state['addAuto']);
    final rejected =
        (await journal.readRecord()).snapshot?['r7Rejections']?[op['group']];
    if (_blocked ||
        store.isAddAutoRejected(op['group'] as String) ||
        op['fence'] != null ||
        rejected != null ||
        op['generation'] != generation ||
        op['intent'] != generation) {
      protocolFail('intent_invalidated');
    }
    if (live) {
      if (op['creationDisabled'] == true ||
          store.isAddAutoCreationDisabled(op['group'] as String)) {
        protocolFail('upgrade_required');
      }
      _deadline(op).requireLive();
      if (owner &&
          state['listHash'] !=
              op['creation']['request']['body']['predecessor_hash']) {
        protocolFail('stale_epoch');
      }
    }
    return op;
  }

  /// Capability loss is a local positive-work fence, never noncommit evidence.
  /// Saved packet, keys, observations and a committed winner remain recoverable.
  Future<void> disableCreation({
    AddAutoFailure reason = AddAutoFailure.upgradeRequired,
  }) {
    store.disableAddAutoCreation();
    return traceAddAuto(
      AddAutoOperation.negotiate,
      side,
      () => store.transaction((state) async {
        if (state['addAuto'] != null) {
          state['addAuto']['creationDisabled'] = true;
        }
      }),
      phase: AddAutoPhase.recovery,
      degradedOutcome: reason,
    );
  }

  /// Invoked only by the owner's Add action, before any grouped App request.
  Future<int> create(
    Map<String, dynamic> creation,
    String code,
    List<Map<String, dynamic>> chain,
  ) => _trace(AddAutoOperation.publish, () async {
    if (!owner) protocolFail('forbidden');
    final r = protocolMap(creation['request']['body']);
    final parsed = await TrustedAddCode.parse(code);
    if (r['locator'] != parsed['locator'] || chain.isEmpty) {
      protocolFail('scope_mismatch');
    }
    await TrustedAddAuto.verifyCreation(
      creation,
      chain.last,
      r['requester'],
      now(),
    );
    TrustedAddAuto.lifetime(r, now(), self: true);
    final generation = await store.transaction((state) async {
      if (state['listHash'] != r['predecessor_hash'] ||
          state['owner'] != r['owner_key'] ||
          store.binding != r['binding']) {
        protocolFail('stale_epoch');
      }
      if (state['addAuto'] != null) {
        final op = await _current(state, state['addAuto']['generation']);
        if (canonicalString(op['creation']) != canonicalString(creation) ||
            op['code'] != code) {
          protocolFail('idempotency_conflict');
        }
        return op['generation'] as int;
      }
      if ((await journal.readRecord())
              .snapshot?['r7Rejections']?[r['group_id']] !=
          null) {
        protocolFail('intent_invalidated');
      }
      state['addAuto'] = {
        'group': r['group_id'],
        'generation': 1,
        'intent': 1,
        'owner': true,
        'fence': null,
        'creation': creation,
        'code': code,
        'chain': chain,
        'issued': r['issued'],
        'expires': r['expires'],
        'state': 'creating',
        'statusReads': 0,
      };
      return 1;
    });
    AddCodeDeadline.create(
      '${deadlineNamespace}_${r['group_id']}',
      r['issued'],
      r['expires'],
      now,
    );
    return generation;
  });

  /// Two independent seals are saved in the same transaction before Put. A
  /// crash or missing ACK can only replay these exact bytes and original time.
  Future<Map<String, dynamic>> publication(
    Map<String, dynamic> bundle,
    int generation,
  ) => _trace(
    AddAutoOperation.publish,
    () => store.transaction((state) async {
      final op = await _current(state, generation);
      TrustedAddAutoAdapter.checkAppBody(
        'trusted_add_auto_offer_result',
        bundle,
      );
      final creation = protocolMap(op['creation']);
      if (canonicalString(bundle['request']) !=
              canonicalString(creation['request']) ||
          canonicalString(bundle['r6_request']) !=
              canonicalString(creation['r6_request'])) {
        protocolFail('scope_mismatch');
      }
      if (op['bundle'] != null &&
          canonicalString(bundle) != canonicalString(op['bundle'])) {
        protocolFail('idempotency_conflict');
      }
      final offer = protocolMap(bundle['offer']),
          ticket = protocolMap(bundle['ticket']);
      final r = protocolMap(creation['request']['body']);
      await TrustedAddAuto.verifyOffer(
        offer,
        protocolMap(creation['request']),
        ticket,
        (op['chain'] as List).map(protocolMap).toList(),
        now(),
      );
      final sibling = protocolMap(bundle['r6_offer']);
      final st = protocolMap(bundle['r6_ticket']);
      final q = protocolMap(offer['body']['invitation']['body']['qr']);
      await TrustedAddCode.verifyMessage('offer', sibling, q['connector_sign']);
      await parseTrustedAddInvitation(
        canonical(sibling['body']['invitation']),
        now(),
      );
      match(protocolMap(sibling['body']), {
        ...protocolMap(r['r6_record']),
        'requester': r['requester'],
        'offer_action_id': r['r6_action_id'],
        'ticket_hash': await TrustedAddAuto.hash(st),
      });
      match(protocolMap(sibling['body']['invitation']['body']), {
        'owner_key': r['owner_key'],
        'epoch': r['predecessor_epoch'],
        'list_hash': r['predecessor_hash'],
        'admin': false,
      });
      final sq = protocolMap(sibling['body']['invitation']['body']['qr']);
      match(sq, {
        for (final k in [
          'binding',
          'issued',
          'expires',
          'connector_id',
          'connector_key_id',
          'connector_sign',
          'connector_enc',
        ])
          k: q[k],
      });
      for (final k in [
        'ticket_id',
        'ticket_key',
        'bootstrap_enc',
        'record_id',
        'record_salt',
      ]) {
        if (ticket[k] == st[k]) protocolFail('scope_mismatch');
      }
      if (sq['secret'] == q['secret'] || sq['pair_id'] == q['pair_id']) {
        protocolFail('scope_mismatch');
      }
      final old = protocolMap(state['list']['body']);
      final devices = (old['devices'] as List).map(protocolMap).toList();
      final route = {
        ...TrustedAddAuto.mode,
        'group_id': op['group'],
        'binding': r['binding'],
        'issued': r['issued'],
        'expires': r['expires'],
        'request_hash': await TrustedAddAuto.hash(creation['request']),
        'requester': devices.singleWhere((d) => d['id'] == r['requester']),
        'predecessor_epoch': r['predecessor_epoch'],
        'predecessor_hash': r['predecessor_hash'],
        'survivors': devices,
        'r6': {
          'revision': 6,
          'ticket_id': st['ticket_id'],
          'pair_id': sq['pair_id'],
          'header': _header(st),
        },
        'r7': {
          'revision': 7,
          'ticket_id': ticket['ticket_id'],
          'pair_id': q['pair_id'],
          'header': _header(ticket),
        },
      };
      TrustedAddAutoAdapter.checkGroupRoute(route);
      if (bundle['route_hash'] != await TrustedAddAuto.hash(route)) {
        protocolFail('receipt_mismatch');
      }
      if (op['put'] != null) return protocolMap(op['put']);
      final put = {
        'type': 'add_auto_group_put',
        'group_id': op['group'],
        'route_hash': bundle['route_hash'],
        'r6_record': await TrustedAddCode.sealRecord(op['code'], st),
        'r7_record': await TrustedAddAuto.sealRecord(op['code'], ticket),
      };
      op['recordHashes'] = await TrustedAddAutoAdapter.verifyPut(route, put);
      await _current(state, generation);
      op['bundle'] = bundle;
      op['route'] = route;
      op['put'] = put;
      op['pairId'] = q['pair_id'];
      op['offerHash'] = await TrustedAddAuto.hash(offer);
      op['state'] = 'publishing';
      return put;
    }),
  );
  static Map<String, dynamic> _header(Map<String, dynamic> ticket) =>
      {...ticket}
        ..remove('ticket_id')
        ..remove('ticket_key')
        ..remove('bootstrap_enc');

  Future<void> stored(Map<String, dynamic> stored, int generation) => _trace(
    AddAutoOperation.publish,
    () => store.transaction((state) async {
      final op = await _current(state, generation);
      TrustedAddAutoAdapter.checkFrame(stored);
      match(stored, {
        'type': 'add_auto_group_stored',
        'group_id': op['group'],
        'route_hash': op['put']['route_hash'],
        ...protocolMap(op['recordHashes']),
      });
      op['stored'] = stored;
    }),
  );
  Future<void> ready(Map<String, dynamic> ready, int generation) => _trace(
    AddAutoOperation.publish,
    () => store.transaction((state) async {
      final op = await _current(state, generation),
          b = protocolMap(op['bundle']);
      await TrustedAddAuto.verifyGroupReady(
        ready,
        protocolMap(b['request']),
        protocolMap(b['offer']),
        protocolMap(b['r6_offer']),
        now(),
      );
      await _current(state, generation);
      op['ready'] = ready;
    }),
  );
  Future<String?> visibleCode(int generation) => _trace(
    AddAutoOperation.publish,
    () => store.transaction((state) async {
      final op = await _current(state, generation);
      return op['stored'] != null && op['ready'] != null
          ? op['code'] as String
          : null;
    }),
  );

  /// Push and App catch-up enter the same verifier. A must retain its genuine
  /// local offer; a connector-supplied replacement cannot authorize signing.
  Future<Map<String, dynamic>> authorize(
    Map<String, dynamic> authorization,
    int generation,
  ) => _trace(
    AddAutoOperation.authorize,
    () => store.transaction((state) async {
      final op = await _current(state, generation);
      if (!owner) protocolFail('forbidden');
      TrustedAddAutoAdapter.checkBootstrap({
        'kind': 'trusted_add_auto_v1',
        'revision': 7,
        'operation': 'authorization',
        'body': authorization,
      });
      final b = protocolMap(op['bundle']);
      match(authorization, {
        ...TrustedAddAuto.mode,
        'group_id': op['group'],
        'binding': store.binding,
        'offer_request': b['request'],
        'offer': b['offer'],
      });
      if (op['approval'] != null) {
        // Protected authorization and its signature were saved atomically.
        // Exact replay needs the live local fence above, not fresh signing or
        // serial re-verification of the same complete chain/proof.
        if (canonicalString(op['authorization']) !=
            canonicalString(authorization)) {
          protocolFail('idempotency_conflict');
        }
        return protocolMap(op['approval']);
      }
      final proof = protocolMap(authorization['proof']);
      final t = protocolMap(proof['transcript']);
      await TrustedAddAuto.verifyOffer(
        protocolMap(b['offer']),
        protocolMap(b['request']),
        protocolMap(b['ticket']),
        (op['chain'] as List).map(protocolMap).toList(),
        now(),
      );
      await TrustedAddAuto.verifyPairProof(
        proof,
        protocolMap(b['offer']),
        protocolMap(t['device']),
        t['device_nonce'],
        now(),
      );
      final ctx = await TrustedAddAuto.acceptanceContext(
        protocolMap(b['offer']),
        t,
        protocolMap(authorization['label']),
      );
      final acceptance = protocolMap(authorization['acceptance']);
      await TrustedAddAuto.verifyMessage(
        'auto-accept',
        acceptance,
        t['device']['sign_key'],
      );
      match(protocolMap(acceptance['body']), ctx);
      final approval = await _signed('auto-approve', {
        ...ctx,
        'acceptance_hash': await TrustedAddAuto.hash(acceptance),
      });
      if (op['approval'] != null &&
          canonicalString(op['approval']) != canonicalString(approval)) {
        protocolFail('idempotency_conflict');
      }
      await _current(state, generation);
      op['authorization'] = authorization;
      op['approval'] = approval;
      return approval;
    }),
  );

  /// The write-ahead rejection survives a failed main-state write. Synchronous
  /// fencing precedes either write; navigation must await this method.
  Future<void> reject(int generation) async {
    _blocked = true;
    store.blockAddAuto();
    await _trace(AddAutoOperation.cancel, () async {
      final saved = protocolMap((await store.readSnapshot())['addAuto']);
      if (saved['generation'] != generation && saved['fence'] == null) {
        protocolFail('intent_invalidated');
      }
      await journal.transaction((j) async {
        final rows = Map<String, dynamic>.from(j['r7Rejections'] as Map? ?? {});
        rows[saved['group']] = {'generation': generation + 1};
        j['r7Rejections'] = rows;
      });
      await store.transaction((state) async {
        final op = protocolMap(state['addAuto']);
        if (op['group'] != saved['group']) protocolFail('intent_invalidated');
        final r = owner
            ? op['creation']['request']['body']
            : (op['request']?['body']);
        if (r != null) {
          final proof = owner
              ? (op['authorization']?['proof'])
              : (op['submission']?['proof']);
          op['cancel'] ??= await _endpointSigned('cancel', {
            ...TrustedAddAuto.mode,
            'group_id': op['group'],
            'binding': r['binding'],
            'pair_id': owner && proof == null ? null : op['pairId'],
            'transcript_hash': proof == null
                ? null
                : await TrustedAddAuto.hash(proof['transcript']),
            'requester': owner ? r['requester'] : op['device']['id'],
            'request_id': hex(randomBytes(16)),
            'reason': 'user_cancelled',
          });
          if (!owner && op['offer'] != null) {
            op['cancelPacket'] ??= await _sealPair(
              op,
              'cancel',
              protocolMap(op['cancel']),
            );
          }
        }
        if (!owner && op['request'] == null && op['terminalAnchor'] != null) {
          op['terminalErasurePending'] = true;
        }
        _eraseBearer(op, retainTicketRecovery: true);
        op['fence'] = 'user_cancelled';
        op['generation'] = generation + 1;
        op['intent'] = null;
        op.remove('code');
        op['state'] = 'rejection_pending';
        if (!owner) state['addAutoContentBlocked'] = true;
      });
    });
  }
}
