// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:math' show Random;

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../core/local_data/local_data_identity.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/storage/shared_secure_storage.dart';
import 'ai_transfer_consent_scope.dart';

/// A storage operation did not produce a definitive verified result. A mutation
/// may already be durable. Runtime denies admission; after restart a verified
/// persisted user-approved grant may be observed. Never display this as denial,
/// successful revocation, or proof that no data was saved.
final class AiTransferConsentIndeterminate implements Exception {
  const AiTransferConsentIndeterminate();
  @override
  String toString() => 'AI transfer consent storage outcome is indeterminate';
}

/// Dedicated persistence seam, never the app's credential or settings exporter.
abstract interface class AiTransferConsentPersistence {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

/// Existing persistence options: non-synchronizing device-only Keychain on
/// Apple, and the shared non-resetting preference policy on Android. Windows
/// retains this store's existing options. Same-device restore may retain Apple
/// items; native persistence/backup behavior still needs platform proof.
/// No biometric prompt, namespace or credential exporter changes.
final class AppleAiTransferConsentPersistence
    implements AiTransferConsentPersistence {
  static const namespace = 'com.marko.unboundchat.ai-transfer-consent.v1';
  static const iosOptions = IOSOptions(
    accountName: namespace,
    accessibility: KeychainAccessibility.first_unlock_this_device,
    synchronizable: false,
  );
  static const macOptions = MacOsOptions(
    accountName: namespace,
    accessibility: KeychainAccessibility.first_unlock_this_device,
    synchronizable: false,
    usesDataProtectionKeychain: true,
  );
  static const _storage = SharedSecureStorage(
    iOptions: iosOptions,
    mOptions: macOptions,
    wOptions: WindowsOptions.defaultOptions,
  );

  @override
  Future<String?> read(String key) => _storage.read(key: key);
  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);
  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

/// Existing device-only record entry. Legacy ordinary grants have no instance ID.
final class _StoredConsentGrant {
  const _StoredConsentGrant(this.scope, this.instanceId);
  final AiTransferConsentScope scope;
  final String? instanceId;
}

/// One shared coordinator serializes reads/writes/erasure across service lifetimes.
/// A failed ordinary transaction poisons this account's in-process admission
/// until a new coordinator is constructed; callers must surface failure, never
/// assume save. Best-effort retirement cleanup never changes admission health.
final class AiTransferConsentStore {
  AiTransferConsentStore(
    this.persistence, {
    this.deadline = InteractionBudgets.network,
  });
  final Duration deadline;
  final AiTransferConsentPersistence persistence;
  Future<void> _tail = Future.value();
  final Set<String> _failed = {};
  final Set<String> _erased = {};
  final Map<String, int> _epochs = {};

  String _key(LocalDataIdentity identity) =>
      identity.isGuest ? 'guest' : 'account.${identity.namespace}';
  int epoch(LocalDataIdentity identity) => _epochs[_key(identity)] ?? 0;
  bool available(LocalDataIdentity identity) =>
      !_failed.contains(_key(identity)) && !_erased.contains(_key(identity));

  Future<T> _exclusive<T>(
    LocalDataIdentity identity,
    Future<T> Function() action, {
    bool poisonOnFailure = true,
    Future<void>? cancelled,
    void Function()? onAbandoned,
    T Function()? onCancelled,
  }) {
    final key = _key(identity);
    var expired = false;
    final result = _tail.then((_) {
      if (expired) throw const AiTransferConsentIndeterminate();
      return action();
    });
    // log-hygiene: ignore The caller receives the typed failure below; this
    // continuation only retains serialization until native I/O actually settles.
    _tail = result.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.storagePolicyMutationTimedOut
              : LogEvents.storagePolicyMutationDegraded,
          fields: asyncFailureFields(
            error,
            source: 'ai_transfer_consent_store',
            operation: 'exclusive',
            category: 'storage',
          ),
        );
      },
    );
    final owned = cancelled == null
        ? result
        : Future.any<T>([
            result,
            cancelled.then<T>((_) {
              expired = true;
              onAbandoned?.call();
              if (onCancelled != null) return onCancelled();
              throw const AiTransferConsentIndeterminate();
            }),
          ]);
    return owned
        .timeout(
          deadline,
          onTimeout: () {
            expired = true;
            onAbandoned?.call();
            if (poisonOnFailure) {
              _failed.add(key);
              throw const AiTransferConsentIndeterminate();
            }
            throw TimeoutException('Consent cleanup deadline exceeded');
          },
        )
        .onError((Object error, StackTrace stack) {
          if (!poisonOnFailure) Error.throwWithStackTrace(error, stack);
          _failed.add(key);
          throw const AiTransferConsentIndeterminate();
        });
  }

  Future<Map<String, _StoredConsentGrant>> _read(
    String key, {
    bool purgeLegacyHermes = true,
  }) async {
    final raw = await persistence.read(key);
    if (raw == null) return {};
    if (utf8.encode(raw).length > 262144) {
      throw const FormatException('Consent record too large');
    }
    final json = jsonDecode(raw);
    if (json is! Map<String, dynamic> ||
        json.length != 2 ||
        json['version'] is! int ||
        (json['version'] != 1 &&
            json['version'] != 2 &&
            json['version'] != 3) ||
        json['grants'] is! List) {
      throw const FormatException('Invalid consent record');
    }
    final values = json['grants'] as List;
    if (values.length > 256) {
      throw const FormatException('Too many consent grants');
    }
    final grants = <String, _StoredConsentGrant>{};
    final instanceIds = <String>{};
    for (final value in values) {
      String? instanceId;
      Object? scopeValue = value;
      if (json['version'] == 3) {
        if (value is! Map<String, dynamic> ||
            value.length != 2 ||
            !value.containsKey('scope') ||
            !value.containsKey('instanceId')) {
          throw const FormatException('Invalid consent grant record');
        }
        scopeValue = value['scope'];
        final candidate = value['instanceId'];
        if (candidate != null) {
          if (candidate is! String ||
              !RegExp(r'^[a-f0-9]{64}$').hasMatch(candidate) ||
              !instanceIds.add(candidate)) {
            throw const FormatException('Invalid consent grant instance');
          }
          instanceId = candidate;
        }
      }
      final scope = AiTransferConsentScope.fromJson(scopeValue);
      if (grants.containsKey(scope.fingerprint)) {
        throw const FormatException('Duplicate consent grants');
      }
      grants[scope.fingerprint] = _StoredConsentGrant(scope, instanceId);
    }
    if (purgeLegacyHermes) {
      final before = grants.length;
      grants.removeWhere(
        (_, grant) => grant.scope.destination.startsWith('hermes:'),
      );
      if (grants.length != before) await _write(key, grants);
    }
    return grants;
  }

  Future<void> _write(
    String key,
    Map<String, _StoredConsentGrant> grants,
  ) async {
    if (grants.isEmpty) {
      await persistence.delete(key);
    } else {
      if (grants.length > 256) {
        throw StateError('Consent grant capacity reached');
      }
      final ordered = grants.keys.toList()..sort();
      final encoded = jsonEncode({
        'version': 3,
        'grants': ordered
            .map(
              (id) => {
                'scope': grants[id]!.scope.toJson(),
                'instanceId': grants[id]!.instanceId,
              },
            )
            .toList(),
      });
      if (utf8.encode(encoded).length > 262144) {
        throw StateError('Consent record capacity reached');
      }
      await persistence.write(key, encoded);
    }
    final observed = await _read(key, purgeLegacyHermes: false);
    if (observed.length != grants.length ||
        !observed.keys.toSet().containsAll(grants.keys) ||
        grants.keys.any(
          (id) => observed[id]?.instanceId != grants[id]!.instanceId,
        )) {
      throw StateError('Consent persistence verification failed');
    }
  }

  /// Includes obsolete configuration scopes so Settings can inspect/revoke them.
  Future<List<AiTransferConsentScope>> list(
    LocalDataIdentity identity,
  ) => _exclusive(identity, () async {
    final key = _key(identity);
    if (!available(identity)) throw StateError('Consent storage unavailable');
    try {
      final grants = await _read(key);
      if (!available(identity)) throw StateError('Consent storage unavailable');
      return List.unmodifiable(grants.values.map((grant) => grant.scope));
    } catch (error) {
      _failed.add(key);
      rethrow;
    }
  });

  /// Removes only retired gateway scopes; ordinary grants and IDs are retained.
  /// Returns -1 when the owner cancels. Failure and timeout stay retryable and
  /// never disable ordinary admission. Native I/O still settles in serial order.
  Future<int> purgeLegacyHermes(
    LocalDataIdentity identity, {
    Future<void>? cancelled,
  }) {
    var current = true;
    // Native I/O cannot be cancelled. Keep serialization until it settles, but
    // forbid a retired cleanup from starting a write after its read returns.
    final cancellation = cancelled?.then((_) => current = false);
    return _exclusive(
      identity,
      () async {
        if (!available(identity) || !current) {
          throw const AiTransferConsentIndeterminate();
        }
        final key = _key(identity);
        final grants = await _read(key, purgeLegacyHermes: false);
        if (!current) throw const AiTransferConsentIndeterminate();
        final before = grants.length;
        grants.removeWhere(
          (_, grant) => grant.scope.destination.startsWith('hermes:'),
        );
        final removed = before - grants.length;
        if (removed != 0) await _write(key, grants);
        return removed;
      },
      poisonOnFailure: false,
      cancelled: cancellation,
      onAbandoned: () => current = false,
      onCancelled: () => -1,
    );
  }

  /// Checks durable storage on every admission, including after a restart.
  Future<bool> contains(LocalDataIdentity identity, String fingerprint) =>
      _exclusive(identity, () async {
        final key = _key(identity);
        if (!available(identity)) return false;
        try {
          return (await _read(key)).containsKey(fingerprint) &&
              available(identity);
        } catch (error) {
          _failed.add(key);
          rethrow;
        }
      });

  /// The freshness callback is checked before and after physical persistence.
  /// If a review goes stale during I/O, remove its grant before settling.
  Future<bool> grant(
    LocalDataIdentity identity,
    AiTransferConsentScope scope,
    bool Function() isCurrent,
  ) => _exclusive(identity, () async {
    final key = _key(identity);
    if (!available(identity) ||
        !isCurrent() ||
        scope.destination.startsWith('hermes:')) {
      return false;
    }
    try {
      final before = await _read(key);
      if (!available(identity) || !isCurrent()) return false;
      final instanceId =
          before[scope.fingerprint]?.instanceId ?? _newGrantInstanceId();
      await _write(key, {
        ...before,
        scope.fingerprint: _StoredConsentGrant(scope, instanceId),
      });
      if (!available(identity) || !isCurrent()) {
        await _write(key, before);
        return false;
      }
      return true;
    } catch (error) {
      _failed.add(key);
      rethrow;
    }
  });

  String _newGrantInstanceId() {
    final random = Random.secure();
    return List.generate(
      32,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  /// Returns exact durable grant ownership, never upgrades a legacy permission.
  /// The caller additionally holds its immutable service/operation authority.
  Future<String?> grantInstanceId(
    LocalDataIdentity identity,
    String fingerprint,
  ) => _exclusive(identity, () async {
    final key = _key(identity);
    if (!available(identity)) return null;
    final grant = (await _read(key))[fingerprint];
    return available(identity) ? grant?.instanceId : null;
  });

  /// Immediately invalidates in-flight tickets; completion requires readback.
  Future<void> revoke(LocalDataIdentity identity, {String? fingerprint}) {
    final key = _key(identity);
    _epochs[key] = epoch(identity) + 1;
    return _exclusive(identity, () async {
      try {
        final grants = fingerprint == null
            ? <String, _StoredConsentGrant>{}
            : await _read(key);
        if (fingerprint != null) grants.remove(fingerprint);
        await _write(key, grants);
        _failed.remove(key);
      } catch (error) {
        _failed.add(key);
        rethrow;
      }
    });
  }

  /// Account erasure fences queued writers and verifies the dedicated record is
  /// absent. Guest and other accounts are untouched. Failure remains retryable.
  Future<void> eraseAccount(LocalDataIdentity identity) {
    if (!identity.isAuthenticated) {
      throw ArgumentError('Authenticated account required');
    }
    _erased.add(_key(identity));
    return revoke(identity);
  }
}
