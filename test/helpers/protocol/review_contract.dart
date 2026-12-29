// SPDX-License-Identifier: MIT
part of '../../unit/protocol/e2e_vectors_test.dart';

// Independent Dart checks of the shared review cases. Stores model one atomic
// caller transaction; they make no claim about a real database or OS process.
Future<Object?> _contractCase(
  Map<String, dynamic> v,
  Map<String, dynamic> list,
) async {
  final x = _map(v['input']);
  switch (v['kind']) {
    case 'approval':
      final store = _PromptStore();
      store.publish(x['review'], x['version']);
      for (final edit in x['edits'] as List) {
        store.publish(edit['review'], edit['version']);
      }
      final result = store.accept(_map(x['answer']));
      if (x['again'] == true) {
        store.accept(_map(x['answer']));
      }
      return result;
    case 'recovery':
      return _checkRecovery(
        _map(x['hint']),
        list,
        Set<String>.from(x['seen'] as List),
      );
    case 'recovery_exchange':
      var store = _RecoveryStore(list);
      final results = <String>[];
      for (final frame in (x['frames'] as List).map(_map)) {
        results.add(await store.accept(frame));
        if (x['reload'] == true) {
          store = _RecoveryStore(list, store.save());
        }
      }
      return results;
    case 'continuation':
      if (x['strategy'] != 'seed') {
        _fail('unsupported_operation');
      }
      return 'seed_only';
    case 'restore':
      final c = _map(x['checkpoint']), r = _map(x['restored']);
      _exact(c, [
        'binding',
        'ledgerThrough',
        'ledgerHash',
        'authenticated',
        'rollbackWitness',
      ]);
      _exact(r, ['binding', 'ledgerThrough', 'ledgerHash', 'records']);
      if (c['authenticated'] != true ||
          c['rollbackWitness'] != true ||
          c['binding'] != r['binding'] ||
          c['ledgerThrough'] != r['ledgerThrough'] ||
          c['ledgerHash'] != r['ledgerHash']) {
        _fail('recovery_blocked');
      }
      final records = r['records'];
      if (records is! List || records.length != c['ledgerThrough']) {
        _fail('recovery_blocked');
      }
      var digest = List<int>.filled(32, 0);
      for (var i = 0; i < records.length; i++) {
        final record = _map(records[i]);
        _exact(record, ['seq', 'identity', 'fingerprint', 'state']);
        if (record['seq'] != i + 1) {
          _fail('recovery_blocked');
        }
        digest = await _sha([...digest, ..._canonical(record)]);
      }
      if (_toHex(digest) != c['ledgerHash']) {
        _fail('recovery_blocked');
      }
      return 'rotation_required';
    case 'scope':
      final scope = _map(x['scope']), mapping = _map(x['mapping']);
      _exact(scope, ['deviceId', 'deviceGeneration', 'capabilityRevision']);
      if (x['sender'] != mapping['endpoint'] ||
          _encode(scope) != _encode(mapping['scope'])) {
        _fail('forbidden');
      }
      return 'scoped';
    case 'preview':
      // A preview is only a cache. Restarting never promotes it to stream data.
      final seq = x['seq'] ?? 2;
      if (x['foreground'] == true && seq != 1) {
        _fail('sequence_gap');
      }
      _canonical(x['payload']);
      final committed = x['foreground'] == true;
      return {'through': committed ? 1 : 0, 'appAck': 0, 'cached': !committed};
    case 'budget':
      var window = -1, fetch = 0, checks = 0, decrypt = 0;
      var failures = 0, retryAt = 0;
      final seen = <String>{}, results = <bool>[];
      for (final call in (x['calls'] as List).map(_map)) {
        final now = call['now'] as int;
        if (call['fail'] == true) {
          final delay = 1000 * (1 << (failures < 9 ? failures : 9));
          failures++;
          retryAt = now + (delay < 300000 ? delay : 300000);
          results.add(true);
          continue;
        }
        if (now < retryAt) {
          results.add(false);
          continue;
        }
        final nextWindow = now ~/ 60000;
        if (nextWindow > window) {
          window = nextWindow;
          fetch = 0;
          checks = 0;
          decrypt = 0;
          seen.clear();
        }
        final f = call['fetch'] as int,
            c = call['checks'] as int,
            d = call['decrypt'] as int;
        final hint = call['hint'] as String;
        if (seen.contains(hint) ||
            fetch + f > 4 ||
            checks + c > 128 ||
            decrypt + d > 32) {
          results.add(false);
          continue;
        }
        seen.add(hint);
        fetch += f;
        checks += c;
        decrypt += d;
        results.add(true);
      }
      return results;
    case 'cleanup':
      return {
        'state': x['state'],
        'secret': ['paired', 'expired', 'cancelled'].contains(x['state'])
            ? null
            : x['secret'],
      };
    case 'blob':
      return _checkBlob(x, Set<String>.from(x['used'] as List));
    case 'membership_prepare':
      final receipts = <String, Map<String, dynamic>>{}, results = <Object>[];
      for (final c in (x['calls'] as List).map(_map)) {
        if (c['cancel'] == true) {
          final matches = receipts.values.where(
            (r) => r['plan_id'] == c['plan_id'],
          );
          if (matches.isEmpty) {
            _fail('revision_conflict');
          }
          matches.single['state'] = 'cancelled';
          results.add('cancelled');
          continue;
        }
        final request = _map(c['request']);
        _exact(request, [
          'clientActionId',
          'expectedEpoch',
          'remove',
          'pair_id',
        ]);
        _bytes(request['clientActionId'], 16);
        _bytes(c['plan_id'], 16);
        final id = request['clientActionId'] as String,
            fingerprint = _encode(request);
        var r = receipts[id];
        if (r != null && r['fingerprint'] != fingerprint) {
          _fail('idempotency_conflict');
        }
        if (r == null) {
          if (receipts.values.any((v) => v['plan_id'] == c['plan_id'])) {
            _fail('idempotency_conflict');
          }
          r = {
            'fingerprint': fingerprint,
            'plan_id': c['plan_id'],
            'state': 'staging',
          };
          receipts[id] = r;
        }
        results.add({'plan_id': r['plan_id'], 'state': r['state']});
      }
      return results;
    case 'membership':
      final p = _map(x['plan']);
      _exact(p, [
        'plan_id',
        'clientActionId',
        'previous',
        'next_epoch',
        'candidate_hash',
      ]);
      var committed = false;
      final results = <String>[];
      for (final c in (x['commits'] as List).map(_map)) {
        if (x['cancel'] == true ||
            c['plan_id'] != p['plan_id'] ||
            c['hash'] != p['candidate_hash']) {
          _fail('revision_conflict');
        }
        results.add(committed ? 'duplicate' : 'committed');
        committed = true;
      }
      return results;
    case 'media_identity':
      final receipts = <String, String>{}, results = <String>[];
      for (final i in (x['intents'] as List).map(_map)) {
        _bytes(i['mediaActionId'], 16);
        final id = i['mediaActionId'] as String, fingerprint = _encode(i);
        final old = receipts[id];
        if (old != null && old != fingerprint) {
          _fail('idempotency_conflict');
        }
        receipts[id] = fingerprint;
        results.add(old == null ? 'allocated' : 'duplicate');
      }
      return results;
  }
  _fail('invalid_shape');
}

class _Replay {
  int through = 0;
  String lastId = '', lastHash = '';
  final int epoch;
  final Map<String, ({int epoch, int seq, String hash})> ids;
  _Replay(this.epoch, this.ids);
  Map<String, dynamic> save() => {
    'epoch': epoch,
    'through': through,
    'lastId': lastId,
    'lastHash': lastHash,
    'ids': [
      for (final e in ids.entries)
        {
          'id': e.key,
          'epoch': e.value.epoch,
          'seq': e.value.seq,
          'hash': e.value.hash,
        },
    ],
  };
  factory _Replay.load(Map<String, dynamic> saved) {
    final s = _map(jsonDecode(jsonEncode(saved)));
    return _Replay(s['epoch'] as int, {
        for (final r in s['ids'] as List)
          r['id'] as String: (
            epoch: r['epoch'] as int,
            seq: r['seq'] as int,
            hash: r['hash'] as String,
          ),
      })
      ..through = s['through'] as int
      ..lastId = s['lastId'] as String
      ..lastHash = s['lastHash'] as String;
  }
  String accept(Map<String, dynamic> s) {
    if (s['epoch'] != epoch) {
      _fail('stale_epoch');
    }
    final seq = s['seq'] as int,
        id = s['id'] as String,
        hash = s['hash'] as String;
    if (seq == through && id == lastId) {
      if (hash != lastHash) {
        _fail('idempotency_conflict');
      }
      return 'duplicate';
    }
    final old = ids[id];
    if (old != null &&
        (old.epoch != epoch || old.seq != seq || old.hash != hash)) {
      _fail('idempotency_conflict');
    }
    if (seq <= through) {
      _fail('replay_rejected');
    }
    if (seq != through + 1) {
      _fail('sequence_gap');
    }
    ids[id] = (epoch: epoch, seq: seq, hash: hash);
    through = seq;
    lastId = id;
    lastHash = hash;
    return 'new';
  }
}

Future<void> _checkList(
  Map<String, dynamic> list,
  String owner, [
  Map<String, dynamic>? previous,
]) async {
  _exact(list, ['body', 'signer', 'signature']);
  final b = _map(list['body']);
  _exact(b, [
    'v',
    'binding',
    'epoch',
    'previous',
    'owner_key',
    'connector',
    'devices',
  ]);
  _canonical(list);
  if (_canonical(list).length > 32768) {
    _fail('limit_exceeded');
  }
  if (b['v'] != 1) {
    _fail('unsupported_version');
  }
  _integer(b['epoch'], 1);
  _bytes(b['previous'], 32);
  _bytes(b['owner_key'], 32);
  _bytes(list['signature'], 64);
  if (b['binding'] is! String ||
      !RegExp(r'^gw-[a-zA-Z0-9_-]{1,80}$').hasMatch(b['binding'] as String)) {
    _fail('invalid_shape');
  }
  final devices = b['devices'];
  if (devices is! List || devices.isEmpty || devices.length > 32) {
    _fail('limit_exceeded');
  }
  final endpoints = [_map(b['connector']), ...devices.map(_map)];
  for (final d in endpoints) {
    _exact(d, ['id', 'key_id', 'sign_key', 'enc_key', 'admin']);
    _bytes(d['id'], 16);
    _bytes(d['key_id'], 16);
    _bytes(d['sign_key'], 32);
    _bytes(d['enc_key'], 32);
    if (d['admin'] is! bool) {
      _fail('invalid_shape');
    }
  }
  if (endpoints.first['admin'] != false) {
    _fail('invalid_shape');
  }
  for (final field in ['id', 'key_id', 'sign_key', 'enc_key']) {
    if (endpoints.map((d) => d[field]).toSet().length != endpoints.length) {
      _fail('invalid_shape');
    }
  }
  final ids = devices.map((d) => d['id'] as String).toList();
  if (ids.join() != ([...ids]..sort()).join()) {
    _fail('invalid_encoding');
  }
  if (b['owner_key'] != owner) {
    _fail('untrusted_signer');
  }
  if (previous == null) {
    if (b['epoch'] != 1 ||
        b['previous'] != '00' * 32 ||
        list['signer'] != 'owner') {
      _fail('list_rollback');
    }
  } else {
    final old = _map(previous['body']);
    if (b['binding'] != old['binding'] ||
        b['epoch'] != (old['epoch'] as int) + 1 ||
        b['previous'] != _toHex(await _sha(_canonical(previous)))) {
      _fail('list_rollback');
    }
    for (final d in [
      _map(old['connector']),
      ...(old['devices'] as List).map(_map),
    ]) {
      final next = endpoints.where((n) => n['id'] == d['id']);
      if (next.isNotEmpty) {
        if (next.single['sign_key'] != d['sign_key']) {
          _fail('untrusted_signer');
        }
        if (next.single['enc_key'] == d['enc_key'] ||
            next.single['key_id'] == d['key_id']) {
          _fail('rotation_required');
        }
      }
    }
    if (list['signer'] != 'owner') {
      _fail('untrusted_signer');
    }
  }
  if (!await _verify(owner, [
    ..._domain('device-list'),
    ..._canonical({'body': b, 'signer': list['signer']}),
  ], list['signature'] as String)) {
    _fail('invalid_signature');
  }
}

Future<String> _checkRecovery(
  Map<String, dynamic> hint,
  Map<String, dynamic> list,
  Set<String> seen,
) async {
  _exact(hint, ['body', 'signature']);
  final b = _map(hint['body']);
  _exact(b, ['v', 'binding', 'epoch', 'list_hash', 'sender', 'id', 'code']);
  _bytes(b['id'], 16);
  _bytes(b['list_hash'], 32);
  _bytes(hint['signature'], 64);
  final lb = _map(list['body']);
  if (_canonical(hint).length > 1024) {
    _fail('limit_exceeded');
  }
  if (b['v'] != 1 ||
      b['binding'] != lb['binding'] ||
      b['epoch'] != lb['epoch'] ||
      b['sender'] != lb['connector']['id'] ||
      b['list_hash'] != _toHex(await _sha(_canonical(list))) ||
      b['code'] != 'stream_reset_required') {
    _fail('invalid_shape');
  }
  if (!await _verify(lb['connector']['sign_key'] as String, [
    ..._domain('recovery'),
    ..._canonical(b),
  ], hint['signature'] as String)) {
    _fail('invalid_signature');
  }
  if (!seen.add(b['id'] as String)) {
    return 'duplicate';
  }
  return 'owner_rotation_requested';
}

Future<String> _checkBlob(Map<String, dynamic> x, Set<String> used) async {
  final proof = _map(x['proof']), session = _map(x['session']);
  _exact(proof, ['body', 'signature']);
  final b = _map(proof['body']);
  _exact(b, [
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
  _bytes(b['session'], 32);
  _bytes(b['file_id'], 16);
  _bytes(b['digest'], 32);
  _bytes(b['nonce'], 32);
  _bytes(proof['signature'], 64);
  final now = x['now'] as int;
  if (b['v'] != 1 ||
      (b['method'] == 'GET' && b['digest'] != '00' * 32) ||
      !['PUT', 'GET'].contains(b['method']) ||
      b['index'] is! int ||
      (b['index'] as int) < 0 ||
      (b['index'] as int) > 1599 ||
      b['expires'] is! int ||
      now >= (b['expires'] as int) ||
      (b['expires'] as int) > now + 60000 ||
      session['active'] != true ||
      (session['expires'] as int) < (b['expires'] as int) ||
      b['session'] != session['id'] ||
      b['origin'] != session['origin'] ||
      b['binding'] != session['binding'] ||
      b['endpoint'] != session['endpoint'] ||
      b['epoch'] != session['epoch'] ||
      used.contains(b['nonce']) ||
      _encode(x['request']) !=
          _encode({
            'method': b['method'],
            'file_id': b['file_id'],
            'index': b['index'],
            'digest': b['digest'],
          })) {
    _fail('unauthenticated');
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
    _fail('forbidden');
  }
  if (!await _verify(x['pk'] as String, [
    ..._domain('blob-auth'),
    ..._canonical(b),
  ], proof['signature'] as String)) {
    _fail('unauthenticated');
  }
  used.add(b['nonce'] as String);
  return 'authorized';
}

class _PromptStore {
  final Map<String, dynamic> state;
  _PromptStore([Map<String, dynamic>? saved])
    : state = saved == null
          ? {'used': <String>[], 'current': null}
          : _map(jsonDecode(jsonEncode(saved)));
  Map<String, dynamic> save() => _map(jsonDecode(jsonEncode(state)));
  void publish(dynamic review, dynamic version) {
    _bytes(version, 32);
    _canonical(review);
    final current = state['current'];
    if (current != null &&
        current['version'] == version &&
        _encode(current['review']) == _encode(review)) {
      return;
    }
    if ((state['used'] as List).contains(version)) {
      _fail('idempotency_conflict');
    }
    (state['used'] as List).add(version);
    state['current'] = {
      'review': jsonDecode(jsonEncode(review)),
      'version': version,
      'submitted': false,
    };
  }

  String accept(Map<String, dynamic> a) {
    _exact(a, [
      'binding',
      'channelId',
      'conversationId',
      'promptMessageId',
      'promptId',
      'optionId',
      'answerId',
      'promptVersion',
    ]);
    final current = state['current'];
    if (current == null ||
        current['submitted'] == true ||
        a['promptVersion'] != current['version']) {
      _fail('prompt_outdated');
    }
    final review = _map(current['review']);
    for (final k in [
      'binding',
      'channelId',
      'conversationId',
      'promptMessageId',
      'promptId',
    ]) {
      if (a[k] != review[k]) {
        _fail('prompt_outdated');
      }
    }
    if (!(review['options'] as List).any((o) => o['id'] == a['optionId'])) {
      _fail('prompt_outdated');
    }
    current['submitted'] = true;
    return 'accepted';
  }
}

class _RecoveryStore {
  final Map<String, dynamic> list, state;
  _RecoveryStore(this.list, [Map<String, dynamic>? saved])
    : state = saved == null
          ? {
              'plan': null,
              'proposals': <dynamic>[],
              'committed': null,
              'cancelled': false,
              'receipts': <dynamic>[],
            }
          : _map(jsonDecode(jsonEncode(saved)));
  Map<String, dynamic> save() => _map(jsonDecode(jsonEncode(state)));
  Future<String> accept(Map<String, dynamic> frame) async {
    if (_canonical(frame).length > 65536) {
      _fail('limit_exceeded');
    }
    _exact(frame, ['body', 'signature']);
    final b = _map(frame['body']), lb = _map(list['body']);
    _exact(b, [
      'v',
      'binding',
      'epoch',
      'list_hash',
      'sender',
      'id',
      'plan_id',
      'kind',
      'payload',
    ]);
    _bytes(b['id'], 16);
    _bytes(b['plan_id'], 16);
    _bytes(b['list_hash'], 32);
    _bytes(frame['signature'], 64);
    if (b['v'] != 1 ||
        b['binding'] != lb['binding'] ||
        b['epoch'] != lb['epoch'] ||
        b['list_hash'] != _toHex(await _sha(_canonical(list)))) {
      _fail('invalid_shape');
    }
    final endpoints = [
      _map(lb['connector']),
      ...(lb['devices'] as List).map(_map),
    ];
    final matches = endpoints.where((d) => d['id'] == b['sender']);
    if (b['sender'] != 'owner' && matches.isEmpty) {
      _fail('untrusted_signer');
    }
    final pk = b['sender'] == 'owner'
        ? lb['owner_key']
        : matches.single['sign_key'];
    if (!await _verify(pk as String, [
      ..._domain('recovery-exchange'),
      ..._canonical(b),
    ], frame['signature'] as String)) {
      _fail('invalid_signature');
    }
    final digest = _toHex(await _sha(_canonical(frame)));
    final receipts = state['receipts'] as List;
    final old = receipts.where((r) => r[0] == b['id']);
    if (old.isNotEmpty) {
      if (old.single[1] != digest) {
        _fail('idempotency_conflict');
      }
      return 'duplicate';
    }
    if (state['committed'] != null || state['cancelled'] == true) {
      _fail('revision_conflict');
    }
    if (b['kind'] == 'plan') {
      final p = _map(b['payload']);
      _exact(p, [
        'clientActionId',
        'next_epoch',
        'previous',
        'remove',
        'added',
      ]);
      _bytes(p['clientActionId'], 16);
      _bytes(p['previous'], 32);
      if (b['sender'] != lb['connector']['id']) {
        _fail('untrusted_signer');
      }
      final remove = p['remove'];
      if (state['plan'] != null ||
          p['next_epoch'] != (lb['epoch'] as int) + 1 ||
          p['previous'] != b['list_hash'] ||
          p['added'] != null ||
          remove is! List ||
          remove.length > 32 ||
          remove.toSet().length != remove.length ||
          remove.any(
            (id) => !(lb['devices'] as List).any((d) => d['id'] == id),
          ) ||
          remove.length == (lb['devices'] as List).length) {
        _fail('revision_conflict');
      }
      state['plan'] = {
        ..._map(jsonDecode(jsonEncode(p))),
        'plan_id': b['plan_id'],
      };
    } else {
      final p = state['plan'];
      if (p == null || p['plan_id'] != b['plan_id']) {
        _fail('revision_conflict');
      }
      final survivors = endpoints
          .where((d) => !(p['remove'] as List).contains(d['id']))
          .toList();
      final proposals = state['proposals'] as List;
      if (b['kind'] == 'proposal') {
        final proposal = _map(b['payload']);
        _exact(proposal, ['body', 'signature']);
        final q = _map(proposal['body']);
        _exact(q, [
          'plan_id',
          'binding',
          'next_epoch',
          'previous',
          'endpoint_id',
          'key_id',
          'enc_key',
        ]);
        _bytes(q['endpoint_id'], 16);
        _bytes(q['key_id'], 16);
        _bytes(q['enc_key'], 32);
        _bytes(proposal['signature'], 64);
        final peers = survivors.where((d) => d['id'] == b['sender']);
        if (peers.isEmpty ||
            q['endpoint_id'] != b['sender'] ||
            q['plan_id'] != p['plan_id'] ||
            q['binding'] != lb['binding'] ||
            q['next_epoch'] != p['next_epoch'] ||
            q['previous'] != p['previous'] ||
            q['key_id'] == peers.single['key_id'] ||
            q['enc_key'] == peers.single['enc_key'] ||
            proposals.any((v) => v['body']['endpoint_id'] == b['sender'])) {
          _fail('revision_conflict');
        }
        if (!await _verify(peers.single['sign_key'] as String, [
          ..._domain('key-proposal'),
          ..._canonical(q),
        ], proposal['signature'] as String)) {
          _fail('invalid_signature');
        }
        proposals.add(jsonDecode(jsonEncode(proposal)));
      } else if (b['kind'] == 'commit') {
        if (b['sender'] != 'owner') {
          _fail('untrusted_signer');
        }
        final nextList = _map(b['payload']);
        await _checkList(nextList, lb['owner_key'] as String, list);
        final nb = _map(nextList['body']);
        final next = [
          _map(nb['connector']),
          ...(nb['devices'] as List).map(_map),
        ];
        if (next.length != survivors.length ||
            next.first['id'] != lb['connector']['id'] ||
            proposals.length != survivors.length) {
          _fail('revision_conflict');
        }
        for (final d in survivors) {
          final ns = next.where((n) => n['id'] == d['id']);
          final qs = proposals.where(
            (v) => v['body']['endpoint_id'] == d['id'],
          );
          if (ns.isEmpty || qs.isEmpty) {
            _fail('revision_conflict');
          }
          final n = ns.single, q = _map(qs.single['body']);
          if (n['key_id'] != q['key_id'] ||
              n['enc_key'] != q['enc_key'] ||
              n['admin'] != d['admin']) {
            _fail('revision_conflict');
          }
        }
        state['committed'] = jsonDecode(jsonEncode(nextList));
      } else if (b['kind'] == 'cancel') {
        _exact(b['payload'], []);
        if (b['sender'] != 'owner') {
          _fail('untrusted_signer');
        }
        state['cancelled'] = true;
      } else {
        _fail('invalid_shape');
      }
    }
    receipts.add([b['id'], digest]);
    return b['kind'] == 'commit'
        ? 'committed'
        : b['kind'] == 'cancel'
        ? 'cancelled'
        : 'staged';
  }
}
