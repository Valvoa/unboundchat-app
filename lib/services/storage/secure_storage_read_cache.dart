// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Process-memory snapshots shared by handles using the same storage policy.
/// Values and physical key names never enter diagnostics or another store.
final class SecureStorageReadCache {
  SecureStorageReadCache._(this._store);

  final Object _store;

  static final _stores = Expando<SecureStorageReadCache>();
  static final _live = <WeakReference<SecureStorageReadCache>>[];
  // Cache only the measured idle path. Device/binding authority, database keys,
  // credentials and unknown future slots must observe OS invalidation on every
  // read, including after a successful durability readback or a missing value.
  static final _snapshotKey = RegExp(
    r'^(?:unboundchat\.(?:guest|[0-9a-f]{64})\.)?'
    r'(?:e2e_gateways_v1|e2e_v1\.gw-[a-zA-Z0-9_-]{1,80}\.state)$',
  );

  static bool _canRetain(String key, String? value) {
    if (!key.endsWith('.state') || value == null) return true;
    final record = jsonDecode(value);
    // Incomplete records are not idle snapshots. Pairing journals can embed
    // secrets inside state; only retain them after terminal cleanup removes the
    // material, so established bindings still benefit from the idle cache.
    return record is Map &&
        (record['mode'] == 'e2e_v1' || record['retired'] == true) &&
        !_containsKeyMaterial(record);
  }

  static const _keyMaterialFields = {
    'secret',
    'seed',
    'signing',
    'encryption',
    'ownerSeed',
    'code',
    'ticket',
  };

  static bool _containsKeyMaterial(Object? value) {
    if (value is Map) {
      return value.entries.any(
        (entry) =>
            (_keyMaterialFields.contains(entry.key) && entry.value != null) ||
            _containsKeyMaterial(entry.value),
      );
    }
    return value is List && value.any(_containsKeyMaterial);
  }

  static SecureStorageReadCache forStore(Object store) {
    final existing = _stores[store];
    if (existing != null) return existing;
    final cache = SecureStorageReadCache._(store);
    _stores[store] = cache;
    _live.removeWhere((ref) => ref.target == null);
    _live.add(WeakReference(cache));
    return cache;
  }

  /// Called after quiescing owners on partition change, reset and erasure.
  static void clearAll() {
    for (final ref in _live) {
      ref.target?.clear();
    }
    _live.removeWhere((ref) => ref.target == null);
  }

  final _values = <String, String?>{};
  final _pending = <String, Future<String?>>{};
  final _versions = <String, Object>{};
  final _listeners = <String, void Function(String?)>{};
  final _clock = Stopwatch()..start();
  int _hits = 0, _misses = 0, _coalesced = 0;
  int _protectedBypasses = 0, _stateBypasses = 0;

  Future<String?> read(String key, Future<String?> Function() load) {
    _reportIfDue();
    if (!_snapshotKey.hasMatch(key)) {
      _misses++;
      _protectedBypasses++;
      return Future<String?>.sync(load);
    }
    final store = _store;
    // Other owners of the same physical record may use a different plugin
    // handle. Successful writes/deletes must invalidate their readers too.
    if (store is FlutterSecureStorage && !_listeners.containsKey(key)) {
      void changed(String? _) => invalidate(key);
      _listeners[key] = changed;
      store.registerListener(key: key, listener: changed);
    }
    if (_values.containsKey(key)) {
      _hits++;
      return Future.value(_values[key]);
    }
    // Until a state read settles, it may still contain admission material.
    // Sharing that in-flight result could conceal a later backend failure.
    final canCoalesce = !key.endsWith('.state');
    final pending = canCoalesce ? _pending[key] : null;
    if (pending != null) {
      _coalesced++;
      return pending;
    }
    _misses++;
    final version = _versions.putIfAbsent(key, Object.new);
    // The native wrapper owns started/ok/error diagnostics for cache misses.
    final result = () async {
      try {
        final value = await Future<String?>.sync(load);
        if (identical(_versions[key], version) && _canRetain(key, value)) {
          _values[key] = value;
        } else if (identical(_versions[key], version)) {
          _stateBypasses++;
        }
        return value;
      } finally {
        if (identical(_versions[key], version)) unawaited(_pending.remove(key));
      }
    }();
    if (canCoalesce) _pending[key] = result;
    return result;
  }

  /// Invalidate both before dispatch and after settlement: an uncertain write
  /// must not leave an old value or an overlapping read trusted in memory.
  Future<T> mutate<T>(String key, Future<T> Function() mutation) async {
    invalidate(key);
    try {
      return await mutation();
    } finally {
      invalidate(key);
    }
  }

  void invalidate(String key) {
    _values.remove(key);
    _pending.remove(key);
    _versions.remove(key);
  }

  void clear() {
    final store = _store;
    if (store is FlutterSecureStorage) {
      for (final entry in _listeners.entries) {
        store.unregisterListener(key: entry.key, listener: entry.value);
      }
    }
    _listeners.clear();
    _values.clear();
    _pending.clear();
    _versions.clear();
    _report();
    AppLogger.instance.event(LogEvents.storageSecureStorageCacheCleared);
  }

  void _reportIfDue() {
    if (_clock.elapsed >= const Duration(seconds: 10)) _report();
  }

  void _report() {
    AppLogger.instance.event(
      LogEvents.storageSecureStorageCacheObserved,
      fields: {
        'hitCount': LogValue.count(_hits),
        'missCount': LogValue.count(_misses),
        'coalescedCount': LogValue.count(_coalesced),
        'entryCount': LogValue.count(_values.length),
        'protectedBypassCount': LogValue.count(_protectedBypasses),
        'stateBypassCount': LogValue.count(_stateBypasses),
        'elapsedMs': LogValue.elapsed(_clock.elapsed),
      },
    );
    _hits = _misses = _coalesced = 0;
    _protectedBypasses = _stateBypasses = 0;
    _clock.reset();
  }
}
