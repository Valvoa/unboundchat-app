// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:math';

import 'protocol.dart';

/// An immutable prompt as rendered. Answer versions never come from a later lookup.
final class ReviewedPrompt {
  ReviewedPrompt(Map<String, dynamic> review, this.version)
    : review = protocolMap(jsonDecode(jsonEncode(review))) {
    requireHex(version, 32);
    canonical(this.review);
  }
  final Map<String, dynamic> review;
  final String version;

  Map<String, dynamic> answer(String option, String answerId) => {
    for (final k in [
      'binding',
      'channelId',
      'conversationId',
      'promptMessageId',
      'promptId',
    ])
      k: review[k],
    'optionId': option,
    'answerId': answerId,
    'promptVersion': version,
  };

  /// Exact app-v3 action body; binding stays in the encrypted envelope header.
  Map<String, dynamic> action(String option, String answerId) {
    final result = answer(option, answerId)..remove('binding');
    return {'type': 'answer_prompt', ...result};
  }
}

/// Persist this state with the action receipt before releasing dispatch work.
final class PromptStore {
  PromptStore({Set<String>? used}) : used = used ?? {};
  factory PromptStore.fromJson(Map<String, dynamic> saved) {
    final store = PromptStore(used: Set<String>.from(saved['used']));
    final current = saved['current'];
    if (current != null) {
      store._current = ReviewedPrompt(
        protocolMap(current['review']),
        current['version'] as String,
      );
      store._submitted = current['submitted'] as bool;
    }
    return store;
  }
  Map<String, dynamic> toJson() => {
    'used': used.toList(),
    'current': _current == null
        ? null
        : {
            'review': _current!.review,
            'version': _current!.version,
            'submitted': _submitted,
          },
  };
  final Set<String> used;
  ReviewedPrompt? _current;
  bool _submitted = false;

  void publish(Map<String, dynamic> review, String version) {
    final next = ReviewedPrompt(review, version);
    if (_current?.version == version &&
        canonicalString(_current?.review) == canonicalString(review)) {
      return;
    }
    if (!used.add(version)) protocolFail('idempotency_conflict');
    _current = next;
    _submitted = false;
  }

  String accept(Map<String, dynamic> answer) {
    exact(answer, [
      'binding',
      'channelId',
      'conversationId',
      'promptMessageId',
      'promptId',
      'optionId',
      'answerId',
      'promptVersion',
    ]);
    final current = _current;
    if (current == null ||
        _submitted ||
        answer['promptVersion'] != current.version) {
      protocolFail('prompt_outdated');
    }
    for (final key in [
      'binding',
      'channelId',
      'conversationId',
      'promptMessageId',
      'promptId',
    ]) {
      if (answer[key] != current.review[key]) protocolFail('prompt_outdated');
    }
    if (!(current.review['options'] as List).any(
      (o) => o['id'] == answer['optionId'],
    )) {
      protocolFail('prompt_outdated');
    }
    _submitted = true;
    return 'accepted';
  }
}

/// Recovery is public control, outside the envelope stream and event cursor.
Future<String> checkRecovery(
  Map<String, dynamic> hint,
  Map<String, dynamic> list,
  Set<String> seen,
) async {
  exact(hint, ['body', 'signature']);
  final b = protocolMap(hint['body']), lb = protocolMap(list['body']);
  exact(b, ['v', 'binding', 'epoch', 'list_hash', 'sender', 'id', 'code']);
  requireHex(b['id'], 16);
  requireHex(b['list_hash'], 32);
  requireHex(hint['signature'], 64);
  if (canonical(hint).length > 1024) protocolFail('limit_exceeded');
  if (b['v'] != 1 ||
      b['binding'] != lb['binding'] ||
      b['epoch'] != lb['epoch'] ||
      b['list_hash'] != hex(await sha256(canonical(list))) ||
      b['sender'] != lb['connector']['id'] ||
      b['code'] != 'stream_reset_required') {
    protocolFail('invalid_shape');
  }
  if (!await verifySignature(lb['connector']['sign_key'], [
    ...domain('recovery'),
    ...canonical(b),
  ], hint['signature'])) {
    protocolFail('invalid_signature');
  }
  return seen.add(b['id'] as String) ? 'owner_rotation_requested' : 'duplicate';
}

/// These flags must come from a trusted recovery adapter, never a wire frame.
Future<String> restoreAllowed(
  Map<String, dynamic> checkpoint,
  Map<String, dynamic> restored,
) async {
  exact(checkpoint, [
    'binding',
    'ledgerThrough',
    'ledgerHash',
    'authenticated',
    'rollbackWitness',
  ]);
  exact(restored, ['binding', 'ledgerThrough', 'ledgerHash', 'records']);
  if (checkpoint['authenticated'] != true ||
      checkpoint['rollbackWitness'] != true ||
      checkpoint['binding'] != restored['binding'] ||
      checkpoint['ledgerThrough'] != restored['ledgerThrough'] ||
      checkpoint['ledgerHash'] != restored['ledgerHash']) {
    protocolFail('recovery_blocked');
  }
  final records = restored['records'];
  if (records is! List || records.length != checkpoint['ledgerThrough']) {
    protocolFail('recovery_blocked');
  }
  var digest = List<int>.filled(32, 0);
  for (var i = 0; i < records.length; i++) {
    final r = protocolMap(records[i]);
    exact(r, ['seq', 'identity', 'fingerprint', 'state']);
    if (r['seq'] != i + 1) protocolFail('recovery_blocked');
    digest = await sha256([...digest, ...canonical(r)]);
  }
  if (hex(digest) != checkpoint['ledgerHash']) protocolFail('recovery_blocked');
  return 'rotation_required';
}

String scopedSender(
  String sender,
  Map<String, dynamic> scope,
  Map<String, dynamic> mapping,
) {
  exact(scope, ['deviceId', 'deviceGeneration', 'capabilityRevision']);
  if (sender != mapping['endpoint'] ||
      canonicalString(scope) != canonicalString(mapping['scope'])) {
    protocolFail('forbidden');
  }
  return 'scoped';
}

String continuationStrategy(String strategy) {
  if (strategy != 'seed') protocolFail('unsupported_operation');
  return 'seed_only';
}

/// Cache-only background ownership. It has no authority to ACK application data.
final class PreviewCache {
  int through = 0;
  final int appAck = 0;
  final cache = <int, String>{};
  void preview(int seq, Object? payload) {
    cache[seq] = canonicalString(payload);
  }

  void foreground(int seq, Object? payload) {
    if (seq != through + 1) protocolFail('sequence_gap');
    canonical(payload);
    cache.remove(seq);
    through = seq;
  }
}

/// Serialize this budget under the same native lease for all notification actors.
final class WorkBudget {
  int window = -1,
      fetch = 0,
      checks = 0,
      decrypt = 0,
      failures = 0,
      retryAt = 0;
  final seen = <String>{};
  bool take(int now, String hint, int fetch, int checks, int decrypt) {
    for (final n in [now, fetch, checks, decrypt]) {
      requireInteger(n);
    }
    if (now < retryAt) return false;
    final nextWindow = now ~/ 60000;
    if (nextWindow > window) {
      window = nextWindow;
      this.fetch = this.checks = this.decrypt = 0;
      seen.clear();
    }
    if (seen.contains(hint) ||
        this.fetch + fetch > 4 ||
        this.checks + checks > 128 ||
        this.decrypt + decrypt > 32) {
      return false;
    }
    seen.add(hint);
    this.fetch += fetch;
    this.checks += checks;
    this.decrypt += decrypt;
    return true;
  }

  void succeeded() {
    failures = retryAt = 0;
  }

  void failed(int now) {
    retryAt = now + min(300000, 1000 * (1 << min(failures++, 9)));
  }
}

Map<String, dynamic> pairCleanup(String state, String? secret) => {
  'state': state,
  'secret': ['paired', 'expired', 'cancelled'].contains(state) ? null : secret,
};

/// Session-bound HTTPS proof checks, with caller-owned durable one-use nonces.
Future<String> checkBlob(
  Map<String, dynamic> proof,
  Map<String, dynamic> session,
  Map<String, dynamic> request,
  String pk,
  Set<String> used,
  int now,
) async {
  exact(proof, ['body', 'signature']);
  final b = protocolMap(proof['body']);
  exact(b, [
    'v',
    'session',
    'origin',
    'binding',
    'endpoint',
    'epoch',
    'method',
    'file_id',
    'index',
    'digest',
    'nonce',
    'expires',
  ]);
  requireHex(b['session'], 32);
  requireHex(b['file_id'], 16);
  requireHex(b['digest'], 32);
  requireHex(b['nonce'], 32);
  requireHex(proof['signature'], 64);
  if (b['v'] != 1 ||
      (b['method'] == 'GET' && b['digest'] != '00' * 32) ||
      !['PUT', 'GET'].contains(b['method']) ||
      b['index'] is! int ||
      b['index'] < 0 ||
      b['index'] > 1599 ||
      b['expires'] is! int ||
      now >= b['expires'] ||
      b['expires'] > now + 60000 ||
      session['active'] != true ||
      session['expires'] < b['expires'] ||
      b['session'] != session['id'] ||
      b['origin'] != session['origin'] ||
      b['binding'] != session['binding'] ||
      b['endpoint'] != session['endpoint'] ||
      b['epoch'] != session['epoch'] ||
      used.contains(b['nonce']) ||
      canonicalString(request) !=
          canonicalString({
            'method': b['method'],
            'file_id': b['file_id'],
            'index': b['index'],
            'digest': b['digest'],
          })) {
    protocolFail('unauthenticated');
  }
  if (!(session['grants'] as List).any(
    (g) =>
        g['method'] == b['method'] &&
        g['file_id'] == b['file_id'] &&
        g['chunks'] is int &&
        g['chunks'] >= 1 &&
        g['chunks'] <= 1600 &&
        b['index'] < g['chunks'],
  )) {
    protocolFail('forbidden');
  }
  if (!await verifySignature(pk, [
    ...domain('blob-auth'),
    ...canonical(b),
  ], proof['signature'])) {
    protocolFail('unauthenticated');
  }
  used.add(b['nonce'] as String);
  return 'authorized';
}

/// Exact retry receipts for membership preparation and terminal cancellation.
final class MembershipPrepares {
  final receipts = <String, Map<String, dynamic>>{};
  Map<String, dynamic> prepare(Map<String, dynamic> request, String planId) {
    exact(request, ['clientActionId', 'expectedEpoch', 'remove', 'pair_id']);
    requireHex(request['clientActionId'], 16);
    requireHex(planId, 16);
    final fingerprint = canonicalString(request),
        id = request['clientActionId'] as String;
    var old = receipts[id];
    if (old != null && old['fingerprint'] != fingerprint) {
      protocolFail('idempotency_conflict');
    }
    if (old == null) {
      if (receipts.values.any((r) => r['plan_id'] == planId)) {
        protocolFail('idempotency_conflict');
      }
      old = {'fingerprint': fingerprint, 'plan_id': planId, 'state': 'staging'};
      receipts[id] = old;
    }
    return {'plan_id': old['plan_id'], 'state': old['state']};
  }

  void cancel(String planId) {
    final matches = receipts.values.where((r) => r['plan_id'] == planId);
    if (matches.length != 1) protocolFail('revision_conflict');
    matches.single['state'] = 'cancelled';
  }
}

/// A prepared membership CAS with an immutable candidate hash.
final class MembershipPlan {
  MembershipPlan(this.plan) {
    exact(plan, [
      'plan_id',
      'clientActionId',
      'previous',
      'next_epoch',
      'candidate_hash',
    ]);
  }
  final Map<String, dynamic> plan;
  bool cancelled = false, committed = false;
  String commit(String planId, String hash) {
    if (cancelled ||
        planId != plan['plan_id'] ||
        hash != plan['candidate_hash']) {
      protocolFail('revision_conflict');
    }
    final result = committed ? 'duplicate' : 'committed';
    committed = true;
    return result;
  }

  void cancel(String planId) {
    if (planId != plan['plan_id'] || committed) {
      protocolFail('revision_conflict');
    }
    cancelled = true;
  }
}

/// Lifetime media-action identities refuse changed retry inputs.
final class MediaIntents {
  final receipts = <String, String>{};
  String accept(Map<String, dynamic> intent) {
    requireHex(intent['mediaActionId'], 16);
    final id = intent['mediaActionId'] as String,
        fingerprint = canonicalString(intent),
        old = receipts[id];
    if (old != null && old != fingerprint) protocolFail('idempotency_conflict');
    receipts[id] = fingerprint;
    return old == null ? 'allocated' : 'duplicate';
  }
}
