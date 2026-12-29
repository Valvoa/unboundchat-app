// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import '../../../core/async/bounded.dart';
import '../../../core/utils/log_ref.dart';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../../core/local_data/local_data_identity.dart';
import '../device_key_store.dart';
import '../../storage/secure_storage_read_cache.dart';
import 'protocol.dart';
import 'protocol_state_compaction.dart';
import '../../../core/errors/exceptions.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../../logging/log_event.dart';

/// One foreground actor owns a binding. Independent-engine readers never mutate
/// it; the owning actor may journal background mailbox storage maintenance.
///
/// A single protected record commits pins, content, receipts and sender outbox
/// together. This is not a cross-process lease or a hardware rollback witness.
enum ProtocolRecord { state, authority, addCodeRejection }

/// Lifecycle of a readable protected binding record; corruption still throws.
enum ProtocolRecordState {
  /// No protected record remains for this binding.
  absent,

  /// Private state was erased and replaced by the stale-handle fence.
  retired,

  /// The record can supply a protected snapshot.
  active,
}

/// Binding-scoped, foreground-only atomic protected state.
final class SecureProtocolStore {
  SecureProtocolStore({
    required LocalDataIdentity identity,
    required this.binding,
    this.record = ProtocolRecord.state,
    FlutterSecureStorage storage = DeviceKeyStore.platformStorage,
    required this.requireCurrent,
  }) : _storage = storage,
       _identity = identity,
       _generation = _generations[identity.namespace ?? 'guest'] ?? 0,
       _bindingGeneration =
           _bindingGenerations['${identity.namespace ?? 'guest'}.$binding'] ??
           0,
       _identityKey = identity.namespace ?? 'guest',
       _key =
           'unboundchat.${identity.namespace ?? 'guest'}.e2e_v1.$binding.${record.name}' {
    requireBinding(binding);
  }

  /// Partition-scoped departure journal, separate from every enrollable binding.
  /// The existing protected queue, quota, wipe and identity fences still apply.
  SecureProtocolStore.departures({
    required LocalDataIdentity identity,
    FlutterSecureStorage storage = DeviceKeyStore.platformStorage,
    required this.requireCurrent,
  }) : _storage = storage,
       _identity = identity,
       record = ProtocolRecord.state,
       binding = r'$departures',
       _generation = _generations[identity.namespace ?? 'guest'] ?? 0,
       _bindingGeneration = 0,
       _identityKey = identity.namespace ?? 'guest',
       _key = 'unboundchat.${identity.namespace ?? 'guest'}.e2e_v1.departures';

  final String binding;
  final ProtocolRecord record;
  final FlutterSecureStorage _storage;
  SecureStorageReadCache get _cache =>
      SecureStorageReadCache.forStore(_storage);

  Future<String?> _read() => _cache.read(_key, () => _storage.read(key: _key));
  final LocalDataIdentity _identity;
  final String _identityKey;
  final int _generation;
  final int _bindingGeneration;
  String get _bindingOwner => '$_identityKey.$binding';
  final String _key;
  bool _addCodeBlocked = false;
  String? _lastAddCodeOffer;
  String? _lastAddAutoGroup;
  static final _addCodeFences = <String, Set<String>>{};
  static final _addAutoFences = <String, Set<String>>{};
  static final _pendingAddAutoFences = <String, int>{};
  static final _addAutoCreationFences = <String, Set<String>>{};
  static final _pendingAddAutoCreationFences = <String, int>{};

  /// Capability withdrawal fences in-flight positive work before queued I/O.
  /// This never revokes historical read, cancellation or committed-key rights.
  void disableAddAutoCreation() {
    final group = _lastAddAutoGroup;
    if (group == null) {
      _pendingAddAutoCreationFences[_key] = _bindingGeneration;
    } else {
      (_addAutoCreationFences[_key] ??= <String>{}).add(group);
    }
  }

  /// Creation fences are shared by reconstructed handles in this process.
  bool isAddAutoCreationDisabled(String group) {
    if (_pendingAddAutoCreationFences[_key] == _bindingGeneration) {
      (_addAutoCreationFences[_key] ??= <String>{}).add(group);
      _pendingAddAutoCreationFences.remove(_key);
    }
    return _addAutoCreationFences[_key]?.contains(group) ?? false;
  }

  static const _retiredRecord = {'v': 1, 'retired': true};
  static final _retiredEncoding = jsonEncode(_retiredRecord);

  /// Synchronous intent closes this foreground install path before storage I/O.
  void blockAddCode() {
    _addCodeBlocked = true;
    final offer = _lastAddCodeOffer;
    if (offer != null) {
      (_addCodeFences[_key] ??= <String>{}).add(offer);
    }
    final group = _lastAddAutoGroup;
    if (group != null) (_addAutoFences[_key] ??= <String>{}).add(group);
  }

  /// All foreground handles observe rejection before either durable write.
  /// Persistence failure keeps this fence until recovery or identity erasure.
  bool isAddAutoRejected(String group) {
    if (_pendingAddAutoFences[_key] == _bindingGeneration) {
      (_addAutoFences[_key] ??= <String>{}).add(group);
      _pendingAddAutoFences.remove(_key);
    }
    return _addAutoFences[_key]?.contains(group) ?? false;
  }

  /// A reconstructed r7 handle may not know its group before the first read.
  /// Fence this record generation synchronously, then bind the permanent fence
  /// to the saved group when admission/verification next observes it. Fresh
  /// binding generations do not inherit an unresolved older-generation fence.
  void blockAddAuto() {
    blockAddCode();
    if (_lastAddAutoGroup == null) {
      _pendingAddAutoFences[_key] = _bindingGeneration;
    }
  }

  /// Related protected journals share this partition and ownership guard.
  SecureProtocolStore related(ProtocolRecord record) {
    _requireOwner();
    return SecureProtocolStore(
      identity: _identity,
      binding: binding,
      record: record,
      storage: _storage,
      requireCurrent: requireCurrent,
    );
  }

  /// Every content path checks both the install record and write-ahead intent.
  /// Legacy and owner endpoints retain their ordinary membership authority.
  Future<void> requireAddCodeAdmission(Map<String, dynamic> state) async {
    final automatic = state['addAuto'];
    if (automatic != null && automatic['owner'] != true) {
      final joining = (await SecureProtocolStore(
        identity: _identity,
        binding: 'gw-add-code-local',
        storage: _storage,
        requireCurrent: requireCurrent,
      ).readRecord()).snapshot?['r7Joining'];
      final rejection = (await related(
        ProtocolRecord.addCodeRejection,
      ).readRecord()).snapshot?['r7Rejections']?[automatic['group']];
      if (_addCodeBlocked ||
          isAddAutoRejected(automatic['group'] as String) ||
          rejection != null ||
          (joining?['group'] == automatic['group'] &&
              joining?['rejection'] != null) ||
          state['addAutoContentBlocked'] != false ||
          automatic['fence'] != null ||
          automatic['state'] != 'paired' ||
          automatic['intent'] != automatic['generation']) {
        protocolFail('local_rejected');
      }
    }
    final op = state['addCode'];
    if (op == null || op['owner'] == true) return;
    final journal = await related(ProtocolRecord.addCodeRejection).readRecord();
    final joining = (await SecureProtocolStore(
      identity: _identity,
      binding: 'gw-add-code-local',
      storage: _storage,
      requireCurrent: requireCurrent,
    ).readRecord()).snapshot?['joining'];
    if (_addCodeBlocked ||
        (_addCodeFences[_key]?.contains(op['offerHash']) ?? false) ||
        (joining?['offerHash'] == op['offerHash'] &&
            joining?['rejection'] != null) ||
        state['addCodeContentBlocked'] != false ||
        op['fence'] != null ||
        op['state'] != 'paired' ||
        op['localConsent'] != op['generation'] ||
        journal.snapshot?['intents']?[op['offerHash']] != null) {
      protocolFail('comparison_required');
    }
  }

  final void Function() requireCurrent;
  static final _changes = StreamController<String>.broadcast();
  static final _failures = <String, ProtocolStateLimitException>{};
  static final _failureChanges = StreamController<String>.broadcast();

  /// Binding/partition scoped status; no protected content enters presentation.
  Stream<ProtocolStateLimitException?> get failures => _watchFailures(_key);

  /// Status observation grants no access to the protected binding record.
  static Stream<ProtocolStateLimitException?> watchFailures(
    LocalDataIdentity identity,
    String binding,
  ) => _watchFailures(
    'unboundchat.${identity.namespace ?? 'guest'}.e2e_v1.$binding.state',
  );

  static Stream<ProtocolStateLimitException?> _watchFailures(String key) =>
      Stream.multi((sink) {
        final subscription = _failureChanges.stream
            .where((changed) => changed == key)
            .listen((_) => sink.add(_failures[key]));
        sink.add(_failures[key]);
        sink.onCancel = subscription.cancel;
      });

  /// Local authority and membership changes, published after durable writes.
  Stream<void> get changes =>
      _changes.stream.where((key) => key == _key).map((_) {});

  static final _queues = <String, Future<void>>{};
  static final _generations = <String, int>{};
  static final _bindingGenerations = <String, int>{};

  /// A lifetime fence, never evidence of membership or installation. Retained
  /// runtime owners use it to distinguish a fresh enrollment from stale routes.
  bool get isCurrentGeneration =>
      _generation == (_generations[_identityKey] ?? 0) &&
      _bindingGeneration == (_bindingGenerations[_bindingOwner] ?? 0);

  void _requireOwner() {
    requireCurrent();
    if (!isCurrentGeneration) {
      protocolFail('recovery_blocked');
    }
  }

  /// A verified fresh offer may replace erased local authority, never an
  /// installed or rejected live join. Hold every record queue while fencing
  /// old handles. Write state last: a crash can only leave the retirement
  /// fence or an empty replacement owned by this exact offer.
  Future<void> replaceRetiredForAddCode(String offerHash) async {
    requireHex(offerHash, 32);
    if (record != ProtocolRecord.state) protocolFail('forbidden');
    // Refuse a live record before reserving sibling queues: its active
    // transaction may itself need one of those queues to finish.
    if ((await readRecord()).state != ProtocolRecordState.retired) {
      protocolFail('pair_used');
    }
    final records = [
      related(ProtocolRecord.authority),
      related(ProtocolRecord.addCodeRejection),
      this,
    ];
    final release = Completer<void>();
    final previous = <Future<void>>[];
    for (final target in records) {
      final queued = _queues[target._key];
      if (queued != null) previous.add(queued);
      _queues[target._key] = release.future;
    }
    try {
      await Future.wait(previous);
      _requireOwner();
      final saved = <Map<String, dynamic>?>[];
      for (final target in records) {
        final raw = await target._read();
        saved.add(raw == null ? null : target._decode(raw));
      }
      if (saved.last?['retired'] != true) protocolFail('pair_used');
      for (final value in saved) {
        if (value == null) continue;
        if (value['retired'] == true) {
          exact(value, ['v', 'retired']);
        } else {
          exact(value, ['v', 'addCodeReplacement']);
          // An interrupted replacement contains no keys or consent. A fresh
          // verified offer may finish erasure even if the old code expired.
          requireHex(value['addCodeReplacement'], 32);
        }
        if (value['v'] != 1) protocolFail('recovery_blocked');
      }
      _requireOwner();
      _bindingGenerations[_bindingOwner] = _bindingGeneration + 1;
      for (final target in records) {
        requireCurrent();
        if (_generation != (_generations[_identityKey] ?? 0) ||
            _bindingGenerations[_bindingOwner] != _bindingGeneration + 1) {
          protocolFail('recovery_blocked');
        }
        final encoded = jsonEncode({'v': 1, 'addCodeReplacement': offerHash});
        await target._cache.mutate(
          target._key,
          () => target._storage.write(key: target._key, value: encoded),
        );
        if (await target._read() != encoded) protocolFail('recovery_blocked');
        _changes.add(target._key);
      }
    } finally {
      release.complete();
      for (final target in records) {
        if (identical(_queues[target._key], release.future)) {
          unawaited(_queues.remove(target._key));
        }
      }
    }
  }

  /// Fences old handles, joins their writes, then erases this partition's
  /// protocol authority and pins. Retirement fences outlive account cutovers,
  /// just like the saved SQL chats they protect from plaintext downgrade.
  /// Whole-account deletion subsequently erases the complete namespace.
  /// The partition hook already stops admission.
  static Future<void> wipeIdentity(
    LocalDataIdentity identity,
    FlutterSecureStorage storage,
  ) async {
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.apiE2eBindingRemovalStarted,
      fields: {'stage': LogValue.token('identity_wipe')},
    );
    SecureStorageReadCache.clearAll();
    final id = identity.namespace ?? 'guest';
    final prefix = 'unboundchat.$id.';
    for (final key
        in _failures.keys.where((k) => k.startsWith(prefix)).toList()) {
      _failures.remove(key);
      _failureChanges.add(key);
    }
    _generations[id] = (_generations[id] ?? 0) + 1;
    _addCodeFences.removeWhere((key, _) => key.startsWith(prefix));
    _addAutoFences.removeWhere((key, _) => key.startsWith(prefix));
    _pendingAddAutoFences.removeWhere((key, _) => key.startsWith(prefix));
    _addAutoCreationFences.removeWhere((key, _) => key.startsWith(prefix));
    _pendingAddAutoCreationFences.removeWhere(
      (key, _) => key.startsWith(prefix),
    );
    await Future.wait([
      for (final e in _queues.entries.toList())
        if (e.key.startsWith('${prefix}e2e_v1.')) e.value,
    ]);
    final records = await storage.readAll();
    final keys = records.keys
        .where(
          (key) =>
              key.startsWith('${prefix}e2e_v1.') ||
              key == '${prefix}e2e_gateways_v1',
        )
        .toList();
    var retained = 0;
    for (final key in keys) {
      // Retain only the exact secret-free encoding produced by retire(). Never
      // retain private payloads merely because they contain a retired flag.
      if (key.startsWith('${prefix}e2e_v1.') &&
          records[key] == _retiredEncoding) {
        retained++;
        continue;
      }
      await storage.delete(key: key);
      if (await storage.read(key: key) != null) {
        protocolFail('recovery_blocked');
      }
    }
    AppLogger.instance.event(
      LogEvents.apiE2eBindingRemovalOk,
      fields: {
        'stage': LogValue.token('identity_wipe'),
        'retainedCount': LogValue.count(retained),
        'removedCount': LogValue.count(keys.length - retained),
        'durationMs': LogValue.elapsed(watch.elapsed),
      },
    );
  }

  /// Mutations are published only after a verified durable secure-store write.
  Future<T> transaction<T>(
    Future<T> Function(Map<String, dynamic>) update,
  ) async {
    final previous = _queues[_key];
    final release = Completer<void>();
    _queues[_key] = release.future;
    try {
      if (previous != null) await previous;
      _requireOwner();
      final raw = await _read();
      final state = raw == null ? <String, dynamic>{'v': 1} : _decode(raw);
      _lastAddCodeOffer = state['addCode']?['offerHash'] as String?;
      _lastAddAutoGroup = state['addAuto']?['group'] as String?;
      if (state['v'] != 1 || state['retired'] == true) {
        protocolFail('recovery_blocked');
      }
      // Repair old near/over-cap records BEFORE the caller allocates more work.
      var compacted = compactProtocolState(state);
      final result = await update(state);
      compacted = compactProtocolState(state) || compacted;
      _requireOwner();
      final encoded = jsonEncode(state);
      // Lifetime replay evidence and unacknowledged wires are never evicted.
      if (utf8.encode(encoded).length > 8 * 1024 * 1024) {
        final error = ProtocolStateLimitException();
        _failures[_key] = error;
        _failureChanges.add(_key);
        _recordSize(state, LogEvents.apiHermesConnectDegraded, error: error);
        throw error;
      }
      // Read-only transactions (idle polls, authority inspection) must not
      // rewrite a protected record and make a native durability round trip.
      if (encoded != raw) {
        await _cache.mutate(
          _key,
          () => _storage.write(key: _key, value: encoded),
        );
        // Mutation invalidates before AND after settlement. This first read
        // therefore verifies native durability and retains that verified value.
        if (await _read() != encoded) protocolFail('recovery_blocked');
      }
      _requireOwner();
      if (_failures.remove(_key) != null) _failureChanges.add(_key);
      if (compacted) _recordSize(state, LogEvents.apiHermesPathObserved);
      _lastAddCodeOffer = state['addCode']?['offerHash'] as String?;
      _lastAddAutoGroup = state['addAuto']?['group'] as String?;
      if (raw != encoded) _changes.add(_key);
      return result;
    } on FormatException {
      rethrow;
    } on Object {
      // Platform errors can quote the private record. Discard their payload.
      throw StateError('E2E secure state unavailable');
    } finally {
      release.complete();
      if (identical(_queues[_key], release.future)) {
        unawaited(_queues.remove(_key));
      }
    }
  }

  /// Atomic protected snapshot for a background reader. It never commits,
  /// creates, prunes or advances foreground stream state.
  Future<Map<String, dynamic>> readSnapshot() async {
    final record = await readRecord();
    if (record.state != ProtocolRecordState.active) {
      protocolFail('recovery_blocked');
    }
    _requireOwner();
    return record.snapshot!;
  }

  /// Reads lifecycle and snapshot together without creating missing state.
  /// Absence and retirement are normal results; unreadable records fail closed.
  Future<({ProtocolRecordState state, Map<String, dynamic>? snapshot})>
  readRecord() async {
    _requireOwner();
    try {
      final raw = await _read();
      _requireOwner();
      if (raw == null) {
        return (state: ProtocolRecordState.absent, snapshot: null);
      }
      final state = _decode(raw);
      _lastAddCodeOffer = state['addCode']?['offerHash'] as String?;
      _lastAddAutoGroup = state['addAuto']?['group'] as String?;
      if (state['v'] != 1) protocolFail('recovery_blocked');
      if (state['retired'] == true) {
        exact(state, ['v', 'retired']);
        return (state: ProtocolRecordState.retired, snapshot: null);
      }
      return (state: ProtocolRecordState.active, snapshot: state);
    } on FormatException {
      rethrow;
    } on Object {
      throw StateError('E2E secure state unavailable');
    }
  }

  /// Ordered unsolicited snapshot pages follow the new scope in the current
  /// authenticated stream. Record completion only AFTER repository application.
  /// A partial conversation page or nonterminal history page grants nothing.
  Future<void> recordEpochReconciliation(
    Map<String, dynamic> payload,
    String listHash,
  ) async {
    if (!const {
      'conversations_result',
      'events_result',
    }.contains(payload['operation'])) {
      return;
    }
    await transaction((s) async {
      if (s['listHash'] != listHash) return;
      _recordEpochReconciliation(
        s,
        payload['operation'] as String,
        protocolMap(payload['body']),
      );
    });
  }

  /// Explicit recovery pagination also runs after upgrades where the connector
  /// has already published its snapshot. A final partial query is insufficient:
  /// conversation pages must start at zero and share a topology revision.
  Future<void> recordRequestedEpochReconciliation(
    String operation,
    Map<String, dynamic> request,
    Map<String, dynamic> result,
    int epoch,
  ) async {
    if (operation != 'conversations' && operation != 'events') return;
    await transaction((s) async {
      if (s['list']['body']['epoch'] != epoch) return;
      _recordEpochReconciliation(
        s,
        '${operation}_result',
        result,
        query: protocolMap(request['query']),
      );
    });
  }

  void _recordEpochReconciliation(
    Map<String, dynamic> s,
    String operation,
    Map<String, dynamic> body, {
    Map<String, dynamic>? query,
  }) {
    final scope = s['appScope'];
    if (scope == null ||
        body['deviceGeneration'] != scope['deviceGeneration']) {
      return;
    }
    final saved = s['epochReconciliation'];
    final progress = protocolMap(
      saved?['deviceGeneration'] == scope['deviceGeneration'] &&
              saved?['capabilityRevision'] == scope['capabilityRevision']
          ? saved
          : <String, dynamic>{},
    );
    progress['deviceGeneration'] = scope['deviceGeneration'];
    progress['capabilityRevision'] = scope['capabilityRevision'];
    if (operation == 'conversations_result' &&
        body['capabilityRevision'] == scope['capabilityRevision']) {
      var complete = body['nextAfter'] == null;
      if (query != null) {
        if (query['after'] == 0) {
          progress['topology'] = body['topologyRevision'];
          progress['after'] = 0;
        }
        final contiguous =
            progress['after'] == query['after'] &&
            progress['topology'] == body['topologyRevision'];
        complete = complete && contiguous;
        progress['after'] = contiguous ? body['nextAfter'] : null;
      }
      if (complete) progress['snapshot'] = true;
    }
    if (operation == 'events_result' &&
        body['kind'] == 'empty' &&
        progress['snapshot'] == true &&
        (query == null || query['after'] == body['nextCursor'])) {
      progress['history'] = true;
    }
    progress['listHash'] = s['listHash'];
    s['epochReconciliation'] = progress;
  }

  bool oldEpochReleaseReady(Map<String, dynamic> state) =>
      state['epochReconciliation']?['listHash'] == state['listHash'] &&
      state['epochReconciliation']?['snapshot'] == true &&
      state['epochReconciliation']?['history'] == true &&
      state['epochReconciliation']?['deviceGeneration'] ==
          state['appScope']?['deviceGeneration'] &&
      state['epochReconciliation']?['capabilityRevision'] ==
          state['appScope']?['capabilityRevision'] &&
      (state['inbox'] as List? ?? []).isEmpty &&
      (state['deferredEvents'] as Map? ?? {}).isEmpty &&
      !(state['quarantinedEvents'] as List? ?? []).any(
        (row) =>
            row['epoch'] == state['list']['body']['epoch'] &&
            row['blocksRecovery'] == true,
      ) &&
      (state['oldEpochRelease']?['epoch'] as int? ?? 1) <
          (state['list']['body']['epoch'] as int);

  /// One page per cycle. Completed epochs form a compact prefix; only the
  /// active (epoch, sender) needs a cursor. Connector IDs cannot change in a
  /// verified list chain. Epochs before this device enrolled simply fetch empty.
  /// These cursors are storage requests (§16), NEVER replay/delivery receipts.
  Future<void> releaseOldEpochCopies(
    Map<String, dynamic> snapshot, {
    required Future<Map<String, dynamic>> Function(Map<String, dynamic>)
    exchange,
    required void Function() checkCurrent,
  }) async {
    final hash = snapshot['listHash'];
    final sender = snapshot['list']['body']['connector']['id'];
    final progress = Map<String, dynamic>.from(
      snapshot['oldEpochRelease'] as Map? ?? {'epoch': 1, 'through': 0},
    );
    final epoch = progress['epoch'] as int;
    var count = 0;
    var targetThrough =
        progress['pendingThrough'] as int? ?? progress['through'] as int;
    void record(LogEvent event, {Object? error}) {
      AppLogger.instance.event(
        event,
        fields: {
          'gateway': LogValue.ref(LogRef.gateway(binding)),
          'epoch': LogValue.count(epoch),
          'count': LogValue.count(count),
          'through': LogValue.count(targetThrough),
          'completedEpoch': LogValue.flag(progress['epoch'] != epoch),
          if (error != null) ...{
            'reason': LogValue.token(e2eFailureReason(error)),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              error is TimeoutException
                  ? AppErrorCode.providerTimeout
                  : AppErrorCode.asyncReadFailed,
            ),
          },
        },
      );
    }

    Future<Map<String, dynamic>> request(Map<String, dynamic> frame) => bounded(
      () async {
        checkCurrent();
        final current = await readSnapshot();
        if (current['listHash'] != hash || !oldEpochReleaseReady(current)) {
          protocolFail('stale_epoch');
        }
        final reply = await exchange(frame);
        if (reply['type'] == 'error') {
          exact(reply, ['type', 'code']);
          // Transport error text is untrusted. Only fixed protocol codes may
          // cross this boundary, including into the bounded error reporter.
          protocolFail(switch (reply['code']) {
            'replay_rejected' => 'replay_rejected',
            'forbidden' => 'recovery_blocked',
            'quota_exceeded' => 'limit_exceeded',
            'unauthenticated' => 'mailbox_unavailable',
            _ => 'mailbox_unavailable',
          });
        }
        return reply;
      }(),
      within: const Duration(seconds: 5),
      onTimeout: LogEvents.syncOldEpochReleaseTimedOut,
      fields: {'epoch': LogValue.count(epoch)},
    );
    Future<void> save() => transaction((s) async {
      checkCurrent();
      if (s['listHash'] != hash || !oldEpochReleaseReady(s)) {
        protocolFail('stale_epoch');
      }
      s['oldEpochRelease'] = Map<String, dynamic>.from(progress);
    });
    record(LogEvents.syncOldEpochReleaseStarted);
    try {
      if (!oldEpochReleaseReady(snapshot)) protocolFail('recovery_blocked');
      if (progress['pendingThrough'] == null) {
        final batch = await request({
          'type': 'fetch',
          'epoch': epoch,
          'sender': sender,
          'after': progress['through'],
          'limit': 32,
        });
        exact(batch, ['type', 'envelopes', 'more']);
        if (batch['type'] != 'batch' ||
            batch['envelopes'] is! List ||
            batch['more'] is! bool ||
            batch['envelopes'].length > 32) {
          protocolFail('invalid_shape');
        }
        var through = progress['through'] as int;
        for (final envelope in batch['envelopes']) {
          final header = protocolMap(protocolMap(envelope)['header']);
          requireInteger(header['seq'], through + 1);
          if (header['epoch'] != epoch ||
              header['sender'] != sender ||
              header['binding'] != binding) {
            protocolFail('invalid_shape');
          }
          through = header['seq'] as int;
          targetThrough = through;
          count++;
        }
        if (count == 0 && batch['more'] == true) {
          // Expired/unreachable indexes provide no legal erase cursor. Retry
          // later; never synthesize a stream end or claim a delivery ACK.
          protocolFail('recovery_blocked');
        }
        progress['done'] = batch['more'] == false;
        if (count > 0) {
          progress['pendingThrough'] = through;
          await save(); // Write ahead of the idempotent external deletion.
        }
      }
      if (progress['pendingThrough'] != null) {
        final reply = await request({
          'type': 'erase',
          'epoch': epoch,
          'sender': sender,
          'through': progress['pendingThrough'],
        });
        exact(reply, ['type']);
        if (reply['type'] != 'erased') protocolFail('invalid_shape');
        progress['through'] = progress.remove('pendingThrough');
      }
      if (progress.remove('done') == true) {
        progress['epoch'] = epoch + 1;
        progress['through'] = 0;
      }
      await save();
      record(LogEvents.syncOldEpochReleaseOk);
    } on Object catch (error) {
      record(
        error is TimeoutException
            ? LogEvents.syncOldEpochReleaseTimedOut
            : LogEvents.syncOldEpochReleaseFailed,
        error: error,
      );
      rethrow;
    }
  }

  /// Erases private content and pins while leaving a fence against stale handles.
  /// Re-enrollment uses fresh endpoint keys and a fresh protected record owner.
  Future<void> retire() => transaction((state) async {
    state.clear();
    state.addAll(_retiredRecord);
  });

  Map<String, dynamic> _decode(String raw) {
    try {
      return protocolMap(jsonDecode(raw));
    } on Object {
      throw const FormatException('recovery_blocked');
    }
  }

  void _recordSize(
    Map<String, dynamic> state,
    LogEvent event, {
    ProtocolStateLimitException? error,
  }) {
    int bytes(Object? value) => utf8.encode(jsonEncode(value)).length;
    final streams = state['streams'] as Map? ?? {};
    final receiptCount = streams.values.fold<int>(0, (count, stream) {
      if (stream is! Map) return count;
      final packed = stream['idsPacked'];
      final ids = stream['ids'];
      return count +
          (packed is String
              ? (packed.length * 3 ~/ 4) ~/ 64
              : ids is List
              ? ids.length
              : 0);
    });
    final other = Map<String, dynamic>.from(state)
      ..removeWhere(
        (key, _) => const {
          'outbox',
          'sentIds',
          'streams',
          'inbox',
          'boot',
          'pendingRequests',
        }.contains(key),
      );
    AppLogger.instance.event(
      event,
      fields: {
        'operation': LogValue.token('protocol_state_compaction'),
        'stage': LogValue.token('protocol_state'),
        'state': LogValue.token(error == null ? 'ok' : 'blocked'),
        'bytes': LogValue.count(bytes(state)),
        'outboxCount': LogValue.count((state['outbox'] as List? ?? []).length),
        'outboxBytes': LogValue.count(bytes(state['outbox'])),
        'sentIdsCount': LogValue.count(
          (state['sentIds'] as List? ?? []).length,
        ),
        'sentIdsBytes': LogValue.count(bytes(state['sentIds'])),
        'streamsCount': LogValue.count((state['streams'] as Map? ?? {}).length),
        'streamsBytes': LogValue.count(bytes(state['streams'])),
        'receiptCount': LogValue.count(receiptCount),
        'inboxCount': LogValue.count((state['inbox'] as List? ?? []).length),
        'inboxBytes': LogValue.count(bytes(state['inbox'])),
        'bootBytes': LogValue.count(bytes(state['boot'])),
        'pendingRequestsCount': LogValue.count(
          (state['pendingRequests'] as Map? ?? {}).length,
        ),
        'pendingRequestsBytes': LogValue.count(bytes(state['pendingRequests'])),
        'otherBytes': LogValue.count(bytes(other)),
        'limitBytes': LogValue.count(8 * 1024 * 1024),
        if (error != null) ...{
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(error.errorCode),
        },
      },
    );
  }
}

/// No ciphertext/content is discarded to make admission fit the storage quota.
final class ProtocolStateLimitException extends FormatException
    with LoggableError {
  ProtocolStateLimitException() : super(AppErrorCode.e2eProtocolStateFull);
  @override
  String get errorCode => AppErrorCode.e2eProtocolStateFull;
  @override
  Map<String, LogValue> get fields => const {};
}

/// Verifies a contiguous chain against durable root/epoch/hash pins.
Future<void> pinDeviceList(
  Map<String, dynamic> state,
  Map<String, dynamic> list,
  String owner, {
  String? recoveryPlanId,
}) async {
  if (state['owner'] != null && state['owner'] != owner) {
    protocolFail('untrusted_signer');
  }
  final previous = state['list'] == null ? null : protocolMap(state['list']);
  final digest = hex(await sha256(canonical(list)));
  if (previous != null && list['body']['epoch'] == previous['body']['epoch']) {
    if (digest != state['listHash']) protocolFail('list_rollback');
    return;
  }
  final active = state['activeMembership'];
  if (active != null &&
      (active['plan_id'] != recoveryPlanId ||
          active['previous'] != state['listHash'])) {
    protocolFail('revision_conflict');
  }
  await verifyDeviceList(list, owner, previous);
  final retired = List<String>.from(state['retired'] as List? ?? []);
  final nextIds = (list['body']['devices'] as List).map((d) => d['id']).toSet();
  if (nextIds.any(retired.contains)) protocolFail('untrusted_signer');
  if (previous != null) {
    for (final d in previous['body']['devices']) {
      if (!nextIds.contains(d['id'])) retired.add(d['id'] as String);
    }
    // Keep sender-lifetime ID indexes while starting each new epoch at one.
    final streams = protocolMap(state['streams'] ?? <String, dynamic>{});
    for (final id in streams.keys.toList()) {
      streams[id] = ReplayState.fromJson(
        protocolMap(streams[id]),
      ).rotated(list['body']['epoch'] as int).toJson();
    }
    state['streams'] = streams;
    state['outbox'] = <Object?>[];
    state['sentIds'] = <String>[];
    state['sendThrough'] = 0;
    state['acked'] = <String, dynamic>{};
    state['ackReceipts'] = <String, dynamic>{};
    state['pendingRequests'] = <String, dynamic>{};
    state.remove('appScope');
    state.remove('epochReconciliation');
  }
  state['retired'] = retired;
  state['list'] = jsonDecode(jsonEncode(list));
  state['listHash'] = digest;
  state['owner'] = owner;
  state['mode'] = 'e2e_v1';
}
